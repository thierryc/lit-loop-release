import Foundation
import FoundationModels
import Hummingbird
import ImageIO
import UniformTypeIdentifiers

// Codex-specific input items are translated only for local routes.
enum CodexResponsesInput {
    struct UnreadableDelegation: LocalizedError {
        static let code = "unreadable_delegation"

        var errorDescription: String? {
            "Codex delegated a task without readable input text. Open a new Codex chat in the same project and paste the task directly, or delegate to a model that supports Codex’s encrypted tasks."
        }
    }

    static func normalizeDelegations(in body: [String: Any]) throws -> [String: Any]? {
        guard var items = body["input"] as? [[String: Any]] else { return nil }
        var changed = false
        for index in items.indices {
            if let message = try delegatedMessage(from: items[index]) {
                items[index] = message
                changed = true
            }
        }
        guard changed else { return nil }
        var result = body
        result["input"] = items
        return result
    }

    static func delegatedMessage(from item: [String: Any]) throws -> [String: Any]? {
        let content: [[String: Any]]
        switch item["type"] as? String {
        case "agent_message":
            content = try delegationContent(item["content"])
        case "function_call_output":
            // The desktop connector sends a fresh chat's prompt without a paired tool call.
            guard item["name"] as? String == "create_thread",
                  item["namespace"] as? String == "codex_app",
                  item["call_id"] == nil || item["call_id"] is NSNull,
                  let output = item["output"] as? String else { return nil }
            content = [["type": "input_text", "text": try threadInput(output)]]
        default:
            return nil
        }
        // Delegated text is user input and must never replace developer instructions.
        return ["type": "message", "role": "user", "content": content]
    }

    private static func threadInput(_ output: String) throws -> String {
        let prefix = "<codex_delegation>\n  <source_thread_id>"
        let suffix = "</input>\n</codex_delegation>"
        guard output.hasPrefix(prefix), output.hasSuffix(suffix) else { throw UnreadableDelegation() }
        let contents = output.dropFirst(prefix.count).dropLast(suffix.count)
        guard let marker = contents.range(of: "</source_thread_id>\n  <input>"),
              UUID(uuidString: String(contents[..<marker.lowerBound])) != nil else {
            throw UnreadableDelegation()
        }
        let prompt = String(contents[marker.upperBound...])
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw UnreadableDelegation() }
        return prompt
    }

    private static func delegationContent(_ content: Any?) throws -> [[String: Any]] {
        var parts: [[String: Any]]
        var untypedPayload: String?
        if let string = content as? String {
            parts = [["type": "input_text", "text": string]]
        } else if let array = content as? [[String: Any]] {
            let privateParts = array.filter { $0["type"] as? String == "encrypted_content" }
            if privateParts.count == 1, array.last?["type"] as? String == "encrypted_content" {
                untypedPayload = privateParts[0]["encrypted_content"] as? String
            }
            parts = array.filter { $0["type"] as? String != "encrypted_content" }
        } else {
            throw UnreadableDelegation()
        }
        func text(_ part: [String: Any]) -> String? {
            switch part["type"] as? String {
            case "input_text", "output_text", "text", nil: return part["text"] as? String
            default: return nil
            }
        }
        // The envelope and its payload may occupy separate input_text parts.
        if let first = parts.first.flatMap(text), first.hasPrefix("Message Type:") {
            var header = ""
            for (index, part) in parts.enumerated() {
                guard let piece = text(part) else { break }
                if !header.isEmpty && !header.hasSuffix("\n") && !piece.hasPrefix("\n") { header += "\n" }
                header += piece.replacingOccurrences(of: "\r\n", with: "\n")
                let lines = header.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false)
                guard lines.count == 4 else { continue }
                guard lines[1].hasPrefix("Task name:"), lines[2].hasPrefix("Sender:") else { break }
                guard lines[3].hasPrefix("Payload:") else { continue }
                let payload = lines[3].dropFirst("Payload:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                parts.removeFirst(index + 1)
                if !payload.isEmpty {
                    parts.insert(["type": "input_text", "text": payload], at: 0)
                } else if parts.isEmpty, let literal = untypedPayload,
                          literal.range(of: #"(?:^|\s)\p{L}{1,24}[ \t]+\p{L}{1,24}(?:\s|[[:punct:]]|$)"#, options: .regularExpression) != nil,
                          !literal.unicodeScalars.contains(where: { CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines).contains($0) }) {
                    // Desktop Codex also places literal task prose in this slot.
                    // Only use it after a complete envelope with no public payload.
                    // Never decode a token or append this field to a readable task.
                    parts = [["type": "input_text", "text": literal]]
                }
                break
            }
        }
        guard parts.compactMap(text).contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw UnreadableDelegation()
        }
        return parts
    }
}

enum NativeEvent: Sendable {
    case text(String)
    case function(name: String, arguments: String)
}

@available(macOS 26, *)
private struct ExternalCall: Error {
    let name: String
    let arguments: String
}

// Codex owns execution. Capture the model's request and return it to the client.
@available(macOS 26, *)
private struct ClientTool: Tool {
    let name: String
    let description: String
    let parameters: GenerationSchema
    func call(arguments: GeneratedContent) async throws -> String {
        throw ExternalCall(name: name, arguments: arguments.jsonString)
    }
}

@available(macOS 26, *)
@MainActor
enum NativeResponses {
    typealias SessionFactory = @MainActor ([any Tool], Transcript) throws -> LanguageModelSession

    struct Request {
        let history: [Transcript.Entry]
        let prompt: [Transcript.Segment]
        let tools: [any Tool]
        let toolMode: String
        let maximumResponseTokens: Int?

        func modelPrompt() throws -> Prompt {
            let parts: [Prompt] = try prompt.map { segment in
                if case .text(let text) = segment { return Prompt(text.content) }
                if #available(macOS 27, *), case .attachment(let item) = segment,
                   case .image(let image) = item.content {
                    return Prompt(Attachment(image.cgImage, orientation: image.orientation))
                }
                throw LoopError("Unsupported prompt attachment.")
            }
            return Prompt(parts)
        }
    }

    typealias UnreadableDelegation = CodexResponsesInput.UnreadableDelegation

    enum UnsupportedCompaction: LocalizedError {
        case encryptedHistory
        case remoteRequest

        var errorDescription: String? {
            switch self {
            case .encryptedHistory:
                "The local model can’t read this chat’s encrypted summary. Start a new Codex chat in the same project, select the local model, and paste a short summary. To continue here, switch back to the model that compacted this chat."
            case .remoteRequest:
                "This local model doesn’t support remote compaction. Start a new Codex chat in the same project, select the local model, and paste a short summary."
            }
        }
    }

    struct ContextOverflow: LocalizedError {
        let input: Int
        let output: Int
        let capacity: Int
        var errorDescription: String? {
            "Apple Intelligence has a \(capacity)-token context. This request needs \(input) input tokens (including instructions and tools) and \(output) response tokens. Use a smaller task or a model with a larger context."
        }
    }

    static func decode(_ data: Data, supportsImages: Bool = false) throws -> Request {
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LoopError("Send a Responses request object.")
        }
        return try decode(body, supportsImages: supportsImages)
    }

    private static func decode(_ body: [String: Any], supportsImages: Bool) throws -> Request {
        guard body["previous_response_id"] as? String == nil else {
            throw LoopError("Send the conversation history with each request.")
        }
        let mode = body["tool_choice"] as? String ?? "auto"
        guard (body["tool_choice"] == nil || body["tool_choice"] is String),
              ["none", "auto", "required"].contains(mode) else {
            throw LoopError("This model supports auto, none, or required tool selection.")
        }
        var tools: [any Tool] = []
        if mode != "none" {
            for spec in body["tools"] as? [[String: Any]] ?? [] where spec["type"] as? String == "function" {
                guard let name = spec["name"] as? String,
                      let parameters = spec["parameters"] as? [String: Any] else {
                    throw LoopError("This model accepts function tools with JSON schemas.")
                }
                let schema = try JSONDecoder().decode(GenerationSchema.self, from: JSONSerialization.data(withJSONObject: parameters))
                tools.append(ClientTool(name: name, description: spec["description"] as? String ?? "", parameters: schema))
            }
        }
        guard mode != "required" || !tools.isEmpty else {
            throw LoopError("This model needs a supported function to satisfy the required tool call.")
        }
        var instructions = [body["instructions"] as? String].compactMap { $0 }
        var history: [Transcript.Entry] = []
        var calls: [String: String] = [:]
        if let input = body["input"] as? String {
            history.append(.prompt(.init(segments: [.text(.init(content: input))])))
        } else if let items = body["input"] as? [[String: Any]] {
            for (index, original) in items.enumerated() {
                let item = try CodexResponsesInput.delegatedMessage(from: original) ?? original
                let type = item["type"] as? String ?? "message"
                switch type {
                case "message":
                    let role = item["role"] as? String
                    let parts = try segments(item["content"], supportsImages: supportsImages && role == "user")
                    switch role {
                    case "system", "developer":
                        instructions.append(parts.compactMap { if case .text(let t) = $0 { t.content } else { nil } }.joined(separator: "\n"))
                    case "assistant": history.append(.response(.init(assetIDs: [], segments: parts)))
                    case "user": history.append(.prompt(.init(segments: parts)))
                    default: throw LoopError("Unsupported message role at input[\(index)].")
                    }
                case "compaction":
                    throw UnsupportedCompaction.encryptedHistory
                case "compaction_trigger":
                    throw UnsupportedCompaction.remoteRequest
                case "function_call":
                    guard let id = item["call_id"] as? String, let name = item["name"] as? String,
                          let args = item["arguments"] as? String else { throw LoopError("Incomplete tool call.") }
                    calls[id] = name
                    history.append(.toolCalls(.init([.init(id: id, toolName: name, arguments: try .init(json: args))])))
                case "function_call_output":
                    guard let id = item["call_id"] as? String, let name = calls[id],
                          let output = item["output"] as? String else { throw LoopError("Missing tool call or result.") }
                    history.append(.toolOutput(.init(id: id, toolName: name, segments: [.text(.init(content: output))])))
                default:
                    throw LoopError("Unsupported Responses input item ‘\(type.prefix(80))’ at input[\(index)].")
                }
            }
        }
        let prompt: [Transcript.Segment]
        if case .prompt(let last) = history.last {
            prompt = last.segments
            history.removeLast()
        } else if case .toolOutput = history.last {
            prompt = [.text(.init(content: "Use the completed tool result to answer the user's request. If it contains the requested information, reply directly."))]
        } else {
            throw LoopError("A prompt is required.")
        }
        guard prompt.contains(where: { if case .text(let text) = $0 { !text.content.isEmpty } else { true } }) else {
            throw LoopError("A prompt is required.")
        }
        if mode == "required" { instructions.append("Call one of the provided tools to answer this request.") }
        let instructionText = instructions.joined(separator: "\n")
        history.insert(.instructions(.init(segments: [.text(.init(content: instructionText))], toolDefinitions: tools.map { .init(tool: $0) })), at: 0)
        return Request(history: history, prompt: prompt, tools: tools,
                       toolMode: mode, maximumResponseTokens: body["max_output_tokens"] as? Int)
    }

    // Permanently unsupported input should reach Codex before the response stream opens.
    nonisolated static func prepareInput(in body: [String: Any], original: Data) throws -> Data {
        if let items = body["input"] as? [[String: Any]] {
            for item in items {
                switch item["type"] as? String {
                case "compaction": throw UnsupportedCompaction.encryptedHistory
                case "compaction_trigger": throw UnsupportedCompaction.remoteRequest
                default: break
                }
            }
        }
        guard let normalized = try CodexResponsesInput.normalizeDelegations(in: body) else { return original }
        return try JSONSerialization.data(withJSONObject: normalized)
    }

    private static func segments(_ content: Any?, supportsImages: Bool) throws -> [Transcript.Segment] {
        if let text = content as? String { return [.text(.init(content: text))] }
        guard let parts = content as? [[String: Any]] else { throw LoopError("Invalid Responses message content.") }
        return try parts.compactMap { part in
            switch part["type"] as? String {
            case "input_text", "output_text", "text", nil:
                guard let text = part["text"] as? String else { throw LoopError("Invalid Responses text part.") }
                return .text(.init(content: text))
            case "input_image":
                guard supportsImages, #available(macOS 27, *) else { throw LoopError("This model does not accept image input.") }
                return try imageSegment(part)
            default: throw LoopError("Unsupported Responses content part ‘\((part["type"] as? String ?? "unknown").prefix(80))’.")
            }
        }
    }

    @available(macOS 27, *)
    private static func imageSegment(_ part: [String: Any]) throws -> Transcript.Segment {
        // Decode only image data supplied by the client. Never read arbitrary file paths or fetch URLs.
        guard let url = part["image_url"] as? String, url.hasPrefix("data:image/"), let comma = url.firstIndex(of: ","),
              url[..<comma].hasSuffix(";base64"), let data = Data(base64Encoded: String(url[url.index(after: comma)...])),
              let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source),
              [UTType.png.identifier, UTType.jpeg.identifier, UTType.webP.identifier, UTType.gif.identifier].contains(type as String),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
              ] as CFDictionary) else { throw LoopError("Send the image as an inline PNG, JPEG, WebP, or GIF data URL.") }
        return .attachment(.init(content: .image(.init(image))))
    }

    private static func decodeAudioInput(_ data: Data, supportsImages: Bool) async throws -> Request {
        guard var body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LoopError("Send a Responses request object.")
        }
        if var items = body["input"] as? [[String: Any]] {
            for i in items.indices {
                guard (items[i]["type"] as? String ?? "message") == "message",
                      items[i]["role"] as? String == "user",
                      var parts = items[i]["content"] as? [[String: Any]] else { continue }
                for j in parts.indices where parts[j]["type"] as? String == "input_audio" {
                    let url: String
                    if let inline = parts[j]["audio_url"] as? String {
                        url = inline
                    } else if let audio = parts[j]["input_audio"] as? [String: String],
                              let format = audio["format"], ["wav", "mp3"].contains(format),
                              let encoded = audio["data"] {
                        url = "data:audio/" + format + ";base64," + encoded
                    } else {
                        throw LoopError("Supply an inline audio_url or base64 WAV or MP3 input_audio data.")
                    }
                    try Task.checkCancellation()
                    let speech = try await AppleSpeech.transcript(forInlineURL: url)
                    parts[j] = ["type": "input_text", "text": speech]
                }
                items[i]["content"] = parts
            }
            body["input"] = items
        }
        return try decode(body, supportsImages: supportsImages)
    }

    // A fresh desktop chat can include a feature guide larger than the model's context.
    // Preserve all other instructions and user content. Only fall back before any tool use.
    static func desktopChatFallback(_ data: Data) throws -> Data? {
        guard var request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              request["model"] as? String == NativeModel.onDeviceAlias,
              request["previous_response_id"] == nil,
              request["tool_choice"] == nil || ["auto", "none"].contains(request["tool_choice"] as? String ?? ""),
              var items = request["input"] as? [[String: Any]],
              items.allSatisfy({ item in
                  item["type"] as? String == "message"
                      && ["developer", "system", "user"].contains(item["role"] as? String ?? "")
              }) else { return nil }
        var foundDesktopGuide = false
        for index in items.indices.reversed() where items[index]["role"] as? String == "developer" {
            guard let content = items[index]["content"] as? [[String: Any]] else { continue }
            let remaining = content.filter { part in
                guard part["type"] as? String == "input_text",
                      let text = part["text"] as? String else { return true }
                let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return !(message.hasPrefix("<app-context>\n# Codex desktop context\n")
                         && message.hasSuffix("</app-context>"))
            }
            if remaining.count != content.count {
                foundDesktopGuide = true
                if remaining.isEmpty { items.remove(at: index) }
                else { items[index]["content"] = remaining }
            }
        }
        guard foundDesktopGuide else { return nil }
        request["input"] = items
        request["tool_choice"] = "none"
        request.removeValue(forKey: "tools")
        let instructions = request["instructions"] as? String ?? ""
        request["instructions"] = instructions + "\nTools are unavailable for this reply. If the task requires a file or other external information, say what you need."
        return try JSONSerialization.data(withJSONObject: request)
    }

    static func events(_ data: Data, supportsImages: Bool = false, supportsAudio: Bool = false, systemBudget: SystemLanguageModel? = nil,
                       overflowSession: SessionFactory? = nil, makeSession: @escaping SessionFactory) -> AsyncThrowingStream<NativeEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = supportsAudio ? try await decodeAudioInput(data, supportsImages: supportsImages) : try decode(data, supportsImages: supportsImages)
                    var sessionFactory = makeSession
                    if #available(macOS 26.4, *), let systemBudget {
                        func inputCount(_ candidate: Request) async throws -> Int {
                            try await systemBudget.tokenCount(for: candidate.history + [.prompt(.init(segments: candidate.prompt))])
                        }
                        var input = try await inputCount(request)
                        let output = max(1, request.maximumResponseTokens ?? 1)
                        if overflowSession == nil, input >= systemBudget.contextSize || output > systemBudget.contextSize - input,
                           let reduced = try desktopChatFallback(data) {
                            request = supportsAudio ? try await decodeAudioInput(reduced, supportsImages: supportsImages) : try decode(reduced, supportsImages: supportsImages)
                            input = try await inputCount(request)
                        }
                        if input >= systemBudget.contextSize || output > systemBudget.contextSize - input {
                            guard let overflowSession else {
                                throw ContextOverflow(input: input, output: output, capacity: systemBudget.contextSize)
                            }
                            sessionFactory = overflowSession
                        }
                    }
                    let prompt = try request.modelPrompt()
                    let mode = request.toolMode
                    let session = try sessionFactory(request.tools, .init(entries: request.history))
                    let options = GenerationOptions(maximumResponseTokens: request.maximumResponseTokens)
                    var length = 0
                    for try await part in session.streamResponse(to: prompt, options: options) {
                        try Task.checkCancellation()
                        let delta = String(part.content.dropFirst(length))
                        length = part.content.count
                        if !delta.isEmpty { continuation.yield(.text(delta)) }
                    }
                    if mode == "required" { throw LoopError("The model did not call the requested tool.") }
                    continuation.finish()
                } catch let failure as LanguageModelSession.ToolCallError {
                    if let call = failure.underlyingError as? ExternalCall {
                        continuation.yield(.function(name: call.name, arguments: call.arguments))
                        continuation.finish()
                    } else { continuation.finish(throwing: failure) }
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// A stateless, token-authenticated endpoint for native model requests from Codex.
struct NativeBridge: Sendable {
    let alias: String
    let token: String
    let port: Int
    var catalogName = "Local model"
    var catalogContext = 4096
    var catalogSupportsImages = false
    var catalogSupportsAudio = false
    var bindHost = "127.0.0.1"
    var transcribe: (@MainActor @Sendable (URL, String?) async throws -> String)?
    let events: @MainActor @Sendable (Data) -> AsyncThrowingStream<NativeEvent, Error>

    var library: ServingLibrary?
    var boundPort: (@Sendable (Int) -> Void)?

    func run(ready: @escaping @Sendable () -> Void = {}) async throws {
        let router = Router()
        let auth = "Bearer " + token
        router.get(RouterPath(CodexIntegration.catalogFilename)) { request, _ -> Response in
            guard request.headers[.authorization] == auth else { return Response(status: .unauthorized) }
            if let library {
                let descriptors = await library.descriptors
                return try Self.json(["models": descriptors.map(\.catalogEntry)])
            }
            guard transcribe == nil || catalogSupportsAudio else { return Response(status: .notFound) }
            return try Self.json(CodexIntegration.modelCatalog(alias: alias, name: catalogName, context: catalogContext, supportsImages: catalogSupportsImages, supportsAudio: catalogSupportsAudio))
        }
        router.get("v1/models") { request, _ -> Response in
            guard request.headers[.authorization] == auth else { return Response(status: .unauthorized) }
            let ids = await library?.descriptors.map(\.alias) ?? [alias]
            return try Self.json(["data": ids.map { ["id": $0, "object": "model"] }, "object": "list"])
        }
        if let transcribe {
            router.post("v1/audio/transcriptions") { request, _ -> Response in
                guard request.headers[.authorization] == auth else { return Response(status: .unauthorized) }
                let buffer = try await request.body.collect(upTo: 25 * 1024 * 1024)
                do {
                    let upload = try AudioUpload(contentType: request.headers[.contentType] ?? "", body: Data(buffer.readableBytesView))
                    guard upload.model == nil || upload.model == alias else { throw LoopError("The requested transcription model is not running.") }
                    let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".audio")
                    try upload.bytes.write(to: temporary, options: [.withoutOverwriting])
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    let text = try await transcribe(temporary, upload.language)
                    return try Self.json(["text": text])
                } catch {
                    return try Self.json(["error": Self.failure(error)], status: .badRequest)
                }
            }
        }
        router.post("v1/responses/compact") { request, _ -> Response in
            guard request.headers[.authorization] == auth else { return Response(status: .unauthorized) }
            if #available(macOS 26, *) {
                return try Self.json(["error": Self.failure(NativeResponses.UnsupportedCompaction.remoteRequest)], status: .badRequest)
            }
            return Response(status: .notImplemented)
        }
        router.post("v1/responses") { request, _ -> Response in
            guard request.headers[.authorization] == auth else { return Response(status: .unauthorized) }
            guard library != nil || transcribe == nil || catalogSupportsAudio else { return Response(status: .notFound) }
            let buffer = try await request.body.collect(upTo: (library != nil || catalogSupportsAudio ? 35 : catalogSupportsImages ? 20 : 4) * 1024 * 1024)
            let wireData = Data(buffer.readableBytesView)
            guard let options = (try? JSONSerialization.jsonObject(with: wireData)) as? [String: Any],
                  let alias = options["model"] as? String else { return Response(status: .badRequest) }
            let events: @MainActor @Sendable (Data) -> AsyncThrowingStream<NativeEvent, Error>
            if let library {
                guard let entry = await library.entry(alias) else { return Response(status: .notFound) }
                let limit = entry.descriptor.supportsAudio ? 35 : entry.descriptor.supportsImages ? 20 : 4
                guard wireData.count <= limit * 1024 * 1024 else { return Response(status: .contentTooLarge) }
                events = { entry.runtime.events($0) }
            } else {
                guard alias == self.alias else { return Response(status: .badRequest) }
                events = self.events
            }
            let data: Data
            do {
                if #available(macOS 26, *) {
                    data = try NativeResponses.prepareInput(in: options, original: wireData)
                } else { data = wireData }
            } catch {
                return try Self.json(["error": Self.failure(error)], status: .badRequest)
            }
            let streaming = options["stream"] as? Bool == true
            let responseID = "resp_" + UUID().uuidString
            let itemID = "item_" + UUID().uuidString
            if streaming {
                return Response(status: .ok, headers: [.contentType: "text/event-stream"], body: .init { writer in
                    var sequence = 0
                    func event(_ type: String, _ fields: [String: Any]) throws -> ByteBuffer {
                        var obj = fields
                        obj["type"] = type
                        obj["sequence_number"] = sequence
                        sequence += 1
                        let json = try JSONSerialization.data(withJSONObject: obj)
                        return .init(string: "event: \(type)\ndata: \(String(decoding: json, as: UTF8.self))\n\n")
                    }
                    var response: [String: Any] = ["id": responseID, "object": "response", "model": alias, "status": "in_progress", "output": []]
                    try await writer.write(event("response.created", ["response": response]))
                    var text = ""
                    var output: [[String: Any]] = []
                    func finishMessage() async throws {
                        guard !text.isEmpty else { return }
                        let item = Self.message(text, id: itemID)
                        let index = output.count
                        let fields: [String: Any] = ["item_id": itemID, "output_index": index, "content_index": 0]
                        try await writer.write(event("response.output_text.done", fields.merging(["text": text]) { _, value in value }))
                        try await writer.write(event("response.content_part.done", fields.merging(["part": ["type": "output_text", "text": text]]) { _, value in value }))
                        try await writer.write(event("response.output_item.done", ["output_index": index, "item": item]))
                        output.append(item)
                        text = ""
                    }
                    let (parts, queue) = AsyncThrowingStream<NativeEvent?, Error>.makeStream()
                    let generation = Task {
                        do {
                            for try await part in await events(data) { queue.yield(part) }
                            queue.finish()
                        } catch { queue.finish(throwing: error) }
                    }
                    // A heartbeat also detects clients that leave while the model is thinking.
                    let heartbeat = Task {
                        while !Task.isCancelled {
                            try await Task.sleep(for: .seconds(1))
                            queue.yield(nil)
                        }
                    }
                    defer { heartbeat.cancel(); generation.cancel() }
                    do {
                        for try await part in parts {
                            guard let part else {
                                try await writer.write(ByteBuffer(string: ": keepalive\n\n"))
                                continue
                            }
                            switch part {
                            case .text(let delta):
                                let index = output.count
                                if text.isEmpty {
                                    let message: [String: Any] = ["id": itemID, "type": "message", "role": "assistant", "content": [], "status": "in_progress"]
                                    try await writer.write(event("response.output_item.added", ["output_index": index, "item": message]))
                                    try await writer.write(event("response.content_part.added", ["item_id": itemID, "output_index": index, "content_index": 0, "part": ["type": "output_text", "text": ""]]))
                                }
                                text += delta
                                try await writer.write(event("response.output_text.delta", ["item_id": itemID, "output_index": index, "content_index": 0, "delta": delta]))
                            case .function(let name, let arguments):
                                try await finishMessage()
                                let index = output.count
                                let tool = Self.function(name, arguments: arguments)
                                var pending = tool
                                pending["status"] = "in_progress"
                                pending["arguments"] = ""
                                try await writer.write(event("response.output_item.added", ["output_index": index, "item": pending]))
                                let fields: [String: Any] = ["item_id": tool["id"]!, "output_index": index]
                                try await writer.write(event("response.function_call_arguments.delta", fields.merging(["delta": arguments]) { _, value in value }))
                                try await writer.write(event("response.function_call_arguments.done", fields.merging(["arguments": arguments]) { _, value in value }))
                                try await writer.write(event("response.output_item.done", ["output_index": index, "item": tool]))
                                output.append(tool)
                            }
                        }
                        try Task.checkCancellation()
                        try await finishMessage()
                        response["output"] = output
                        response["status"] = "completed"
                        try await writer.write(event("response.completed", ["response": response]))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        response["status"] = "failed"
                        response["error"] = Self.failure(error)
                        try await writer.write(event("response.failed", ["response": response]))
                    }
                    try await writer.finish(nil)
                })
            }
            do {
                var text = ""
                var output: [[String: Any]] = []
                for try await part in await events(data) {
                    switch part {
                    case .text(let delta): text += delta
                    case .function(let name, let arguments): output.append(Self.function(name, arguments: arguments))
                    }
                }
                if !text.isEmpty { output.append(Self.message(text, id: itemID)) }
                return try Self.json(["id": responseID, "object": "response", "status": "completed", "model": alias, "output": output])
            } catch {
                return try Self.json(["error": Self.failure(error)], status: .badRequest)
            }
        }
        let app = Application(router: router, configuration: .init(address: .hostname(bindHost, port: port)), onServerRunning: { channel in
            if let port = channel.localAddress?.port { boundPort?(port) }
            ready()
        })
        try await app.run()
    }

    private static func failure(_ error: Error) -> [String: String] {
        var code = "model_error"
        if #available(macOS 26, *), error is NativeResponses.UnsupportedCompaction { code = "unsupported_compaction" }
        if error is CodexResponsesInput.UnreadableDelegation { code = CodexResponsesInput.UnreadableDelegation.code }
        if #available(macOS 26, *), error is NativeResponses.ContextOverflow { code = "context_length_exceeded" }
        if #available(macOS 27, *), case LanguageModelError.contextSizeExceeded = error { code = "context_length_exceeded" }
        if #available(macOS 26, *), case LanguageModelSession.GenerationError.exceededContextWindowSize = error { code = "context_length_exceeded" }
        return ["message": error.localizedDescription, "code": code]
    }

    private static func message(_ text: String, id: String) -> [String: Any] {
        ["id": id, "type": "message", "role": "assistant", "status": "completed", "content": [["type": "output_text", "text": text]]]
    }

    private static func function(_ name: String, arguments: String) -> [String: Any] {
        ["type": "function_call", "id": UUID().uuidString, "call_id": UUID().uuidString, "name": name, "arguments": arguments, "status": "completed"]
    }

    private static func json(_ value: [String: Any], status: HTTPResponse.Status = .ok) throws -> Response {
        let data = try JSONSerialization.data(withJSONObject: value)
        return Response(status: status, headers: [.contentType: "application/json"], body: .init(byteBuffer: .init(bytes: data)))
    }
}
