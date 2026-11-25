import Foundation
import Hummingbird

/// Sparkle negotiates RSS, while GitHub's Contents API needs its raw media type.
/// Serve just the signed feed locally. The archive downloads directly from GitHub.
struct PrivateUpdateFeed: Sendable {
    let url: URL
    let task: Task<Void, Never>

    static func start(token: String, session: URLSession = .shared) async throws -> Self {
        let path = "/" + UUID().uuidString + "/appcast.xml"
        let (ports, ready) = AsyncThrowingStream<Int, Error>.makeStream()
        let task = Task {
            let router = Router()
            router.get(RouterPath(path)) { request, _ -> Response in
                guard request.headers[.origin] == nil, request.head.authority?.hasPrefix("127.0.0.1:") == true else {
                    return Response(status: .forbidden)
                }
                var fetch = URLRequest(url: URL(string: "https://api.github.com/repos/thierryc/lit-loop-release/contents/appcast.xml")!)
                fetch.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
                fetch.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                fetch.cachePolicy = .reloadIgnoringLocalCacheData
                let (data, response) = try await session.data(for: fetch)
                guard let status = (response as? HTTPURLResponse)?.statusCode else { return Response(status: .badGateway) }
                guard status == 200 else { return Response(status: .init(code: status)) }
                return Response(status: .ok, headers: [.contentType: "application/rss+xml", .cacheControl: "no-store"],
                                body: .init(byteBuffer: ByteBuffer(bytes: data)))
            }
            let app = Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0))) { channel in
                if let port = channel.localAddress?.port { ready.yield(port) }
                ready.finish()
            }
            do { try await app.run() } catch { ready.finish(throwing: error) }
            ready.finish()
        }
        do {
            for try await port in ports { return Self(url: URL(string: "http://127.0.0.1:\(port)" + path)!, task: task) }
            throw LoopError("Couldn’t start private update checks.")
        } catch {
            task.cancel()
            throw error
        }
    }
}
