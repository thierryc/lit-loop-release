import AsyncHTTPClient
import Foundation
import Hummingbird
import HTTPTypes
import libzstd

/// One Codex Responses endpoint. Local model IDs share a loopback runtime.
struct SharedPickerRouter: Sendable {
    struct Runtime: Sendable, Equatable, Codable {
        let endpoint: URL
        let key: String
    }

    struct Configuration: Sendable {
        let routes: Routes
        let runtime: Runtime?
    }

    struct Routes: Sendable, Equatable, Codable {
        let openAI: URL
        let openAIModels: Set<String>
        let ollama: URL?
        let ollamaModels: Set<String>
        var localModels: Set<String> = []

        var llama: LlamaServerCatalog?

        func upstream(for model: String?) -> URL? {
            guard let model else { return openAI }
            if openAIModels.contains(model) { return openAI }
            if ollamaModels.contains(model) { return ollama }
            if let llama, llama.models.contains(where: { $0.alias == model }) { return llama.endpoint }
            return nil
        }
    }

    actor RoutingTable {
        private(set) var routes: Routes
        init(_ routes: Routes) { self.routes = routes }
        func replace(with updated: Routes) { routes = updated }
    }

    let routing: RoutingTable
    private let loadConfiguration: @Sendable () async throws -> Configuration

    init(runtime: URL, runtimeKey: String, routes: Routes) {
        let routing = RoutingTable(routes)
        self.routing = routing
        self.loadConfiguration = {
            Configuration(routes: await routing.routes, runtime: Runtime(endpoint: runtime, key: runtimeKey))
        }
    }

    init(routes: Routes, loadConfiguration: @escaping @Sendable () async throws -> Configuration) {
        self.routing = RoutingTable(routes)
        self.loadConfiguration = loadConfiguration
    }

    struct Listener: Sendable {
        let endpoint: URL
        let task: Task<Void, Never>
        let routing: RoutingTable

        func stop() async {
            task.cancel()
            await task.value
        }
    }

    func start(port: Int = 0, id: UUID = UUID()) async throws -> Listener {
        let prefix = "/" + id.uuidString.lowercased() + "/v1"
        let (ports, ready) = AsyncThrowingStream<Int, Error>.makeStream()
        let task = Task {
            let client = HTTPClient(eventLoopGroupProvider: .singleton, configuration: .init(redirectConfiguration: .disallow))
            let router = Router()
            for method in [HTTPRequest.Method.post, .get, .delete, .head] {
                router.on(RouterPath(prefix + "/**"), method: method) { req, _ in
                    try await forward(req, client: client, prefix: prefix)
                }
            }
            let app = Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: port))) { channel in
                if let port = channel.localAddress?.port { ready.yield(port) }
                ready.finish()
            }
            do { try await app.run() } catch { ready.finish(throwing: error) }
            ready.finish()
            try? await client.shutdown()
        }
        do {
            for try await port in ports {
                return Listener(endpoint: URL(string: "http://127.0.0.1:\(port)" + prefix)!, task: task, routing: routing)
            }
            throw LoopError("The shared Codex listener could not start.")
        } catch {
            task.cancel()
            await task.value
            throw error
        }
    }

    private func forward(_ req: Request, client: HTTPClient, prefix: String) async throws -> Response {
        guard req.headers[.origin] == nil, req.head.authority?.hasPrefix("127.0.0.1:") == true else {
            return Response(status: .forbidden)
        }
        if req.headers[.upgrade] != nil || (req.method == .get && req.uri.path == prefix + "/responses") {
            // Codex retries Responses over streaming HTTP after a 426.
            return Response(status: .upgradeRequired)
        }
        guard req.uri.path.hasPrefix(prefix + "/") else { return Response(status: .notFound) }
        let suffix = String(req.uri.path.dropFirst(prefix.count))
        guard !suffix.contains("%"), !suffix.contains(".."), !suffix.contains("\\"), !suffix.contains("//") else {
            return Response(status: .badRequest)
        }
        let limit = 64 * 1024 * 1024
        let wireBody = try await req.body.collect(upTo: limit)
        let body: ByteBuffer
        switch req.headers[.contentEncoding]?.lowercased() ?? "identity" {
        case "identity": body = wireBody
        case "zstd": body = try Self.decodeZstd(wireBody, limit: limit)
        default: return Response(status: .unsupportedMediaType)
        }
        var jsonBody: [String: Any]?
        var model: String?
        if body.readableBytes > 0 {
            guard let json = try? JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any] else {
                return Response(status: .badRequest)
            }
            jsonBody = json
            model = json["model"] as? String
        }
        let configuration = try await loadConfiguration()
        let routes = configuration.routes
        let local = model.map(routes.localModels.contains) ?? false
        let llamaModel = routes.llama?.models.first { $0.alias == model }
        let ollama = model.map(routes.ollamaModels.contains) ?? false
        if (local || ollama || llamaModel != nil) && configuration.runtime == nil {
            return Response(
                status: .serviceUnavailable,
                headers: [.contentType: "application/json"],
                body: .init(byteBuffer: .init(string: #"{"error":{"code":"lit_loop_closed","message":"Open Lit Loop to use this local model."}}"#))
            )
        }
        if local && (req.method != .post || !["/responses", "/responses/compact"].contains(suffix)) {
            return Response(status: .notImplemented)
        }
        if llamaModel != nil && (suffix != "/responses" || req.method != .post) { return Response(status: .notImplemented) }
        guard let destination = local ? configuration.runtime?.endpoint : routes.upstream(for: model) else {
            return Response(status: .badRequest)
        }
        // A Responses submission without a model cannot be assigned to an upstream.
        if model == nil && req.method == .post { return Response(status: .badRequest) }
        var outbound = HTTPClientRequest(url: destination.absoluteString + suffix + (req.uri.query.map { "?" + $0 } ?? ""))
        outbound.method = .init(rawValue: req.method.rawValue)
        let excluded = ["connection", "host", "content-length", "transfer-encoding", "keep-alive", "upgrade", "proxy-authorization", "proxy-connection", "te", "trailer"]
        if local || llamaModel != nil || destination == routes.ollama {
            if local, let runtime = configuration.runtime { outbound.headers.add(name: "Authorization", value: "Bearer " + runtime.key) }
            outbound.headers.add(name: "Content-Type", value: "application/json")
            if let accept = req.headers[.accept] { outbound.headers.add(name: "Accept", value: accept) }
        } else {
            for header in req.headers where !excluded.contains(header.name.canonicalName) && header.name != .contentEncoding {
                outbound.headers.add(name: header.name.rawName, value: header.value)
            }
        }
        var companionBody: [String: Any]?
        if (llamaModel != nil || destination == routes.ollama), suffix == "/responses",
           req.method == .post, let jsonBody {
            do {
                companionBody = try CodexResponsesInput.normalizeDelegations(in: jsonBody)
            } catch let error as CodexResponsesInput.UnreadableDelegation {
                let data = try JSONSerialization.data(withJSONObject: [
                    "error": ["code": CodexResponsesInput.UnreadableDelegation.code, "message": error.localizedDescription]
                ])
                return Response(status: .badRequest, headers: [.contentType: "application/json"],
                                body: .init(byteBuffer: .init(bytes: data)))
            }
        }
        if let llamaModel, var payload = companionBody ?? jsonBody {
            payload["model"] = llamaModel.name
            outbound.body = .bytes(ByteBuffer(bytes: try JSONSerialization.data(withJSONObject: payload)))
        } else if let companionBody {
            outbound.body = .bytes(ByteBuffer(bytes: try JSONSerialization.data(withJSONObject: companionBody)))
        } else if body.readableBytes > 0 {
            outbound.body = .bytes(body)
        }
        let upstream: HTTPClientResponse
        do { upstream = try await client.execute(outbound, timeout: .minutes(15)) }
        catch { throw HTTPError(.badGateway, message: local ? "The local model is unavailable." : "The upstream Codex endpoint is unavailable.") }
        var headers = HTTPFields()
        for field in upstream.headers where !excluded.contains(field.name.lowercased()) {
            if let name = HTTPField.Name(field.name) { headers.append(.init(name: name, value: field.value)) }
        }
        return Response(status: .init(code: Int(upstream.status.code)), headers: headers, body: .init { writer in
            for try await chunk in upstream.body { try await writer.write(chunk) }
            try await writer.finish(nil)
        })
    }

    static func decodeZstd(_ input: ByteBuffer, limit: Int) throws -> ByteBuffer {
        guard input.readableBytes > 0, let decoder = ZSTD_createDCtx() else { throw HTTPError(.badRequest) }
        defer { ZSTD_freeDCtx(decoder) }
        // Bound both decoder history and total output for frames of unknown size.
        guard ZSTD_isError(ZSTD_DCtx_setParameter(decoder, ZSTD_d_windowLogMax, 26)) == 0 else {
            throw HTTPError(.badRequest)
        }
        return try input.withUnsafeReadableBytes { bytes in
            var source = ZSTD_inBuffer(src: bytes.baseAddress, size: bytes.count, pos: 0)
            var result = ByteBuffer()
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                let (remaining, count) = chunk.withUnsafeMutableBytes { storage in
                    var target = ZSTD_outBuffer(dst: storage.baseAddress, size: storage.count, pos: 0)
                    let status = ZSTD_decompressStream(decoder, &target, &source)
                    return (status, target.pos)
                }
                guard ZSTD_isError(remaining) == 0 else { throw HTTPError(.badRequest) }
                guard count <= limit - result.readableBytes else { throw HTTPError(.contentTooLarge) }
                result.writeBytes(chunk.prefix(count))
                if remaining == 0 && source.pos == source.size { return result }
                if count == 0 && source.pos == source.size { throw HTTPError(.badRequest) }
            }
        }
    }
}
