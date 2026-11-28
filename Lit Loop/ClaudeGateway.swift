import Foundation
import HTTPTypes
import Hummingbird

/// Session-local Messages endpoint. Model lookup uses the same lazy runtimes as Codex.
struct ClaudeGateway: Sendable {
    let library: ServingLibrary
    let key: String

    func run(onPort: @escaping @Sendable (Int) -> Void) async throws {
        let router = Router()
        for countOnly in [false, true] {
            let path: RouterPath = countOnly ? "v1/messages/count_tokens" : "v1/messages"
            router.post(path) { request, _ -> Response in
                guard request.headers[HTTPField.Name("x-api-key")!] == key || request.headers[.authorization] == "Bearer " + key else {
                    return try Self.error("Invalid Lit Loop session key.", status: .unauthorized, type: "authentication_error")
                }
                do {
                    let bytes = try await request.body.collect(upTo: 20 * 1024 * 1024)
                    let body = try JSONSerialization.jsonObject(with: Data(bytes.readableBytesView))
                    guard let body = body as? [String: Any], let alias = body["model"] as? String,
                          alias != NativeModel.privateCloudComputeAlias,
                          let entry = await library.entry(alias) else {
                        return try Self.error("Choose an available Lit Loop chat model.", status: .notFound, type: "not_found_error")
                    }
                    let data = try Self.convert(body)
                    let inputCount = Self.estimate(data.count)
                    if countOnly { return try Self.json(["input_tokens": inputCount]) }
                    let events = await entry.runtime.events(data)
                    return try await Self.reply(events, alias: alias, inputCount: inputCount, streaming: body["stream"] as? Bool == true)
                } catch {
                    return try Self.error(error.localizedDescription, status: .badRequest, type: "invalid_request_error")
                }
            }
        }
        let app = Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0)), onServerRunning: { channel in
            if let port = channel.localAddress?.port { onPort(port) }
        })
        try await app.run()
    }

    private static func text(_ content: Any?) throws -> String {
        if let string = content as? String { return string }
        guard let blocks = content as? [[String: Any]] else { throw LoopError("Expected text content.") }
        return try blocks.map { block in
            guard block["type"] as? String == "text", let value = block["text"] as? String else {
                throw LoopError("This content requires a text block.")
            }
            return value
        }.joined(separator: "\n")
    }

    static func convert(_ body: [String: Any]) throws -> Data {
        guard let messages = body["messages"] as? [[String: Any]], !messages.isEmpty else { throw LoopError("Send a conversation.") }
        var input: [[String: Any]] = []
        for message in messages {
            guard let role = message["role"] as? String, ["user", "assistant"].contains(role) else { throw LoopError("Unsupported message role.") }
            if let string = message["content"] as? String {
                input.append(["role": role, "content": string])
                continue
            }
            guard let blocks = message["content"] as? [[String: Any]] else { throw LoopError("Expected message content.") }
            var parts: [[String: Any]] = []
            func flush() {
                if !parts.isEmpty { input.append(["role": role, "content": parts]); parts.removeAll() }
            }
            for block in blocks {
                switch block["type"] as? String {
                case "text":
                    guard let value = block["text"] as? String else { throw LoopError("Missing message text.") }
                    parts.append(["type": role == "user" ? "input_text" : "output_text", "text": value])
                case "image" where role == "user":
                    guard let source = block["source"] as? [String: Any], source["type"] as? String == "base64",
                          let mime = source["media_type"] as? String, let raw = source["data"] as? String else {
                        throw LoopError("Supply an inline image.")
                    }
                    parts.append(["type": "input_image", "image_url": "data:\(mime);base64,\(raw)"])
                case "tool_use" where role == "assistant":
                    flush()
                    guard let id = block["id"] as? String, let name = block["name"] as? String,
                          let args = block["input"] as? [String: Any] else { throw LoopError("Incomplete tool request.") }
                    input.append(["type": "function_call", "call_id": id, "name": name, "arguments": String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)])
                case "tool_result" where role == "user":
                    flush()
                    guard let id = block["tool_use_id"] as? String else { throw LoopError("Missing tool result ID.") }
                    let prefix = block["is_error"] as? Bool == true ? "Tool error: " : ""
                    input.append(["type": "function_call_output", "call_id": id, "output": prefix + (try text(block["content"] ?? ""))])
                default: throw LoopError("This content block is unsupported by the local model.")
                }
            }
            flush()
        }
        var result: [String: Any] = ["input": input]
        if let system = body["system"] { result["instructions"] = try text(system) }
        if let limit = body["max_tokens"] as? Int { result["max_output_tokens"] = limit }
        if let tools = body["tools"] as? [[String: Any]] {
            result["tools"] = try tools.map { tool -> [String: Any] in
                guard let name = tool["name"] as? String, let schema = tool["input_schema"] as? [String: Any] else { throw LoopError("Use local client tools with JSON input schemas.") }
                return ["type": "function", "name": name, "description": tool["description"] as? String ?? "", "parameters": schema]
            }
        }
        if let choice = body["tool_choice"] as? [String: Any] {
            switch choice["type"] as? String {
            case "auto", "none": result["tool_choice"] = choice["type"]
            case "any": result["tool_choice"] = "required"
            default: throw LoopError("Unsupported tool choice.")
            }
        }
        return try JSONSerialization.data(withJSONObject: result)
    }

    // Local runtimes expose generation events but no common tokenizer.
    private static func estimate(_ bytes: Int) -> Int { (bytes + 3) / 4 }
    private static func json(_ value: [String: Any], status: HTTPResponse.Status = .ok) throws -> Response {
        let data = try JSONSerialization.data(withJSONObject: value)
        return Response(status: status, headers: [.contentType: "application/json"], body: .init(byteBuffer: .init(bytes: data)))
    }
    private static func error(_ message: String, status: HTTPResponse.Status, type: String) throws -> Response {
        try json(["type": "error", "error": ["type": type, "message": message]], status: status)
    }

    private static func event(_ type: String, _ fields: [String: Any]) throws -> ByteBuffer {
        var object = fields
        object["type"] = type
        let data = try JSONSerialization.data(withJSONObject: object)
        return .init(string: "event: \(type)\ndata: \(String(decoding: data, as: UTF8.self))\n\n")
    }

    private static func tool(_ name: String, arguments: String) throws -> [String: Any] {
        guard let args = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else { throw LoopError("The model returned invalid tool arguments.") }
        return ["type": "tool_use", "id": "toolu_" + UUID().uuidString, "name": name, "input": args]
    }

    private static func reply(_ events: AsyncThrowingStream<NativeEvent, Error>, alias: String, inputCount: Int, streaming: Bool) async throws -> Response {
        let id = "msg_" + UUID().uuidString
        func message() -> [String: Any] {
            ["type": "message", "id": id, "role": "assistant", "model": alias, "content": [], "stop_reason": NSNull(), "stop_sequence": NSNull(), "usage": ["input_tokens": inputCount, "output_tokens": 0]]
        }
        if !streaming {
            var blocks: [[String: Any]] = [], text = "", size = 0, hasTool = false
            for try await part in events {
                switch part {
                case .text(let delta): text += delta; size += delta.utf8.count
                case .function(let name, let arguments):
                    if !text.isEmpty { blocks.append(["type": "text", "text": text]); text = "" }
                    blocks.append(try tool(name, arguments: arguments)); size += arguments.utf8.count; hasTool = true
                }
            }
            if !text.isEmpty { blocks.append(["type": "text", "text": text]) }
            var result = message()
            result["content"] = blocks
            result["stop_reason"] = hasTool ? "tool_use" : "end_turn"
            result["usage"] = ["input_tokens": inputCount, "output_tokens": estimate(size)]
            return try json(result)
        }
        let start = try event("message_start", ["message": message()])
        return Response(status: .ok, headers: [.contentType: "text/event-stream"], body: .init { writer in
            try await writer.write(start)
            var index = 0, open = false, hasTool = false, size = 0
            do {
                for try await part in events {
                    switch part {
                    case .text(let delta):
                        if !open {
                            try await writer.write(event("content_block_start", ["index": index, "content_block": ["type": "text", "text": ""]]))
                            open = true
                        }
                        try await writer.write(event("content_block_delta", ["index": index, "delta": ["type": "text_delta", "text": delta]]))
                        size += delta.utf8.count
                    case .function(let name, let arguments):
                        if open {
                            try await writer.write(event("content_block_stop", ["index": index]))
                            index += 1; open = false
                        }
                        var block = try tool(name, arguments: arguments)
                        block["input"] = [String: String]()
                        try await writer.write(event("content_block_start", ["index": index, "content_block": block]))
                        try await writer.write(event("content_block_delta", ["index": index, "delta": ["type": "input_json_delta", "partial_json": arguments]]))
                        try await writer.write(event("content_block_stop", ["index": index]))
                        index += 1; size += arguments.utf8.count; hasTool = true
                    }
                }
                if open { try await writer.write(event("content_block_stop", ["index": index])) }
                try await writer.write(event("message_delta", ["delta": ["stop_reason": hasTool ? "tool_use" : "end_turn", "stop_sequence": NSNull()], "usage": ["output_tokens": estimate(size)]]))
                try await writer.write(event("message_stop", [:]))
            } catch is CancellationError { throw CancellationError() }
            catch {
                try await writer.write(event("error", ["error": ["type": "api_error", "message": error.localizedDescription]]))
            }
            try await writer.finish(nil)
        })
    }
}
