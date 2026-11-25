import Foundation

@MainActor
final class LocalResponsesClient {
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    private let apiKey: String

    init(apiKey: String) { self.apiKey = apiKey }

    nonisolated static func endpoint(port: Int) -> URL {
        URL(string: "http://127.0.0.1:\(port)/v1")!
    }

    func checkResponses(port: Int, alias: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "model": alias,
            "input": [
                ["type": "message", "role": "developer", "content": [["type": "input_text", "text": "You are an assistant."]]],
                ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Say hello."]]]
            ],
            "tools": [[
                "type": "function", "name": "check_status",
                "description": "Check the local model status.",
                "parameters": ["type": "object", "properties": [:] as [String: String]]
            ]],
            "max_output_tokens": 16,
            "stream": true
        ])
        let response = try await request("responses", port: port, body: body, timeout: 20)
        let events = String(decoding: response.body, as: UTF8.self)
        for line in events.split(whereSeparator: \.isNewline) where line.hasPrefix("data:") {
            let payload = Data(line.dropFirst(5).utf8)
            guard let event = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { continue }
            switch event["type"] as? String {
            case "response.completed", "response.incomplete":
                if response.status == 200 { return }
            case "response.failed":
                if let details = event["response"] as? [String: Any], let error = details["error"] as? [String: Any],
                   let message = error["message"] as? String { throw LoopError(message) }
            default: break
            }
        }
        throw LoopError("The model could not finish a streaming Responses request (HTTP \(response.status)).")
    }

    func checkToolRoundTrip(port: Int, alias: String) async throws {
        let name = "read_verification_code"
        let tool: [String: Any] = [
            "type": "function", "name": name, "description": "Read the local verification code.",
            "parameters": ["type": "object", "properties": [:] as [String: String]]
        ]
        let question: [String: Any] = [
            "type": "message", "role": "user",
            "content": [["type": "input_text", "text": "Call read_verification_code and repeat the code it returns."]]
        ]
        let first = try await responseOutput([
            "model": alias, "input": [question], "tools": [tool],
            "tool_choice": "required", "max_output_tokens": 512,
            "chat_template_kwargs": ["enable_thinking": false]
        ], port: port)
        guard let call = first.first(where: { $0["type"] as? String == "function_call" && $0["name"] as? String == name }),
              let callID = call["call_id"] as? String, let arguments = call["arguments"] as? String else {
            throw LoopError("The model did not call the verification tool.")
        }

        let code = "loop-" + UUID().uuidString.prefix(8).lowercased()
        let toolCall = ["type": "function_call", "name": name, "call_id": callID, "arguments": arguments]
        let toolOutput = ["type": "function_call_output", "call_id": callID, "output": "The verification code is \(code)."]
        let second = try await responseOutput([
            "model": alias, "input": [question, toolCall, toolOutput],
            "tools": [tool], "tool_choice": "none", "max_output_tokens": 512,
            "chat_template_kwargs": ["enable_thinking": false]
        ], port: port)
        let text = second.filter { $0["type"] as? String == "message" }
            .flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .filter { $0["type"] as? String == "output_text" }
            .compactMap { $0["text"] as? String }.joined(separator: "\n")
        guard text.localizedCaseInsensitiveContains(code) else {
            throw LoopError("The model called the tool and did not repeat the returned verification code.")
        }
    }

    private func responseOutput(_ requestBody: [String: Any], port: Int) async throws -> [[String: Any]] {
        let body = try JSONSerialization.data(withJSONObject: requestBody)
        let response = try await request("responses", port: port, body: body, timeout: 120)
        let result = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]
        guard response.status == 200, let output = result?["output"] as? [[String: Any]] else {
            let reason = (result?["error"] as? [String: Any])?["message"] as? String
            throw LoopError(reason ?? "The Responses API tool check failed (HTTP \(response.status)).")
        }
        return output
    }

    private func request(
        _ path: String, port: Int, body: Data? = nil, timeout: TimeInterval
    ) async throws -> (body: Data, status: Int) {
        let base = Self.endpoint(port: port)
        let url = base.appending(path: path)
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw LoopError("The local server returned an invalid response.")
        }
        return (data, response.statusCode)
    }

}
