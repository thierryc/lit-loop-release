import AppKit
import FoundationModels
import XCTest
@testable import Lit_Loop

@MainActor
final class NativeResponseInputTests: XCTestCase {
    private func body(_ input: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["input": input, "tool_choice": "none"])
    }

    @available(macOS 26, *)
    private func text(_ segments: [Transcript.Segment]) -> [String] {
        segments.compactMap { if case .text(let text) = $0 { text.content } else { nil } }
    }

    private func subagentContext() -> [[String: Any]] {
        var items: [[String: Any]] = ["first", "second", "third"].map {
            ["type": "message", "role": "developer", "content": [["type": "input_text", "text": $0]]]
        }
        items.append(["type": "message", "role": "user", "content": [["type": "input_text", "text": "workspace context"]]])
        return items
    }

    func testReadableSubagentEnvelopePreservesRolesAndTask() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires Foundation Models") }
        var items = subagentContext()
        items.append(["type": "agent_message", "author": "/root", "recipient": "/root/test", "content": [
            ["type": "input_text", "text": "Message Type: NEW_TASK\nTask name: /root/test\nSender: /root\nPayload:\n"],
            ["type": "input_text", "text": "Reply with 27 maple."],
            ["type": "encrypted_content", "encrypted_content": "opaque bytes"]
        ]])
        let request = try NativeResponses.decode(body(items))
        XCTAssertEqual(request.history.count, 2)
        guard case .instructions(let instructions) = request.history[0],
              case .prompt(let history) = request.history[1] else { return XCTFail("Lost instructions or user context") }
        XCTAssertEqual(text(instructions.segments), ["first\nsecond\nthird"])
        XCTAssertEqual(text(history.segments), ["workspace context"])
        XCTAssertEqual(text(request.prompt), ["Reply with 27 maple."])
    }

    func testSplitDelegationIsValidatedBeforeStreaming() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires Foundation Models") }
        var header = ["Message Type: NEW_TASK", "Task name: /root/test", "Sender: /root", "Payload:"]
            .map { ["type": "input_text", "text": $0] }
        header.append(["type": "encrypted_content", "encrypted_content": "opaque"])
        func prepare(_ parts: [[String: String]]) throws -> Data {
            let items = subagentContext() + [["type": "agent_message", "content": parts]]
            let data = try body(items)
            let options = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try NativeResponses.prepareInput(in: options, original: data)
        }
        XCTAssertThrowsError(try prepare(header)) { XCTAssertTrue($0 is NativeResponses.UnreadableDelegation) }
        let data = try prepare(header + [["type": "input_text", "text": "Add 12 and 15."]])
        let request = try NativeResponses.decode(data)
        XCTAssertEqual(text(request.prompt), ["Add 12 and 15."])
        guard case .instructions(let entry) = request.history.first else { return XCTFail("Missing instructions") }
        XCTAssertEqual(text(entry.segments), ["first\nsecond\nthird"])
    }

    func testRecordedOpaqueDelegationAndUnknownItemHaveDifferentErrors() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires Foundation Models") }
        let opaque = ["type": "encrypted_content", "encrypted_content": "secret"]
        XCTAssertThrowsError(try NativeResponses.decode(body([["type": "agent_message", "content": [opaque]]]))) {
            XCTAssertTrue($0.localizedDescription.contains("without readable input text"))
            XCTAssertFalse($0.localizedDescription.contains("secret"))
        }
        let header = ["type": "input_text", "text": "Message Type: NEW_TASK\nTask name: /root/test\nSender: /root\nPayload:\n"]
        XCTAssertThrowsError(try NativeResponses.decode(body(subagentContext() + [["type": "agent_message", "author": "/root", "recipient": "/root/test", "content": [header, opaque]]]))) {
            XCTAssertTrue($0.localizedDescription.contains("without readable input text"))
        }
        for literal in ["What is 12 plus 8?", "Réponds avec un seul mot."] {
            let item: [String: Any] = ["type": "agent_message", "content": [header, ["type": "encrypted_content", "encrypted_content": literal]]]
            let request = try NativeResponses.decode(body([item]))
            XCTAssertEqual(text(request.prompt), [literal])
        }
        let inlineTask = ["type": "input_text", "text": header["text"]! + "Describe this workspace."]
        let inline = try NativeResponses.decode(body([["type": "agent_message", "content": [inlineTask, opaque]]]))
        XCTAssertEqual(text(inline.prompt), ["Describe this workspace."])
        XCTAssertThrowsError(try NativeResponses.decode(body([["type": "unrecognized_item"]]))) {
            XCTAssertTrue($0.localizedDescription.contains("unrecognized_item"))
            XCTAssertTrue($0.localizedDescription.contains("input[0]"))
        }
    }

    func testDesktopThreadHandoffUsesOnlyThePlainTextPrompt() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires Foundation Models") }
        let prompt = "Use README.md. Explain the next step.\nKeep the same project."
        let delegation: [String: Any] = [
            "type": "function_call_output", "name": "create_thread", "namespace": "codex_app",
            "output": """
                <codex_delegation>
                  <source_thread_id>01234567-89ab-4cde-8fab-0123456789ab</source_thread_id>
                  <input>\(prompt)</input>
                </codex_delegation>
                """
        ]
        let payload = try body(subagentContext() + [delegation])
        let options = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let normalized = try NativeResponses.prepareInput(in: options, original: payload)
        let decoded = try NativeResponses.decode(normalized)
        XCTAssertEqual(text(decoded.prompt), [prompt])
        guard case .instructions(let instructions) = decoded.history.first else {
            return XCTFail("Lost the original instructions")
        }
        XCTAssertEqual(text(instructions.segments), ["first\nsecond\nthird"])
        XCTAssertNil(try CodexResponsesInput.delegatedMessage(from: delegation.merging(["call_id": "paired"], uniquingKeysWith: { _, new in new })))
        XCTAssertNil(try CodexResponsesInput.delegatedMessage(from: delegation.merging(["namespace": "other"], uniquingKeysWith: { _, new in new })))
        XCTAssertThrowsError(try CodexResponsesInput.delegatedMessage(from: delegation.merging(["output": "malformed"], uniquingKeysWith: { _, new in new })))
    }

    func testSharedPickerReturnsCompactionErrorBeforeStreaming() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires Foundation Models") }
        let (ports, ready) = AsyncThrowingStream<Int, Error>.makeStream()
        var requests = 0
        let bridge = NativeBridge(alias: "lit-loop-test", token: "test-key", port: 0, events: { _ in
            requests += 1
            return AsyncThrowingStream { continuation in
                continuation.yield(.text("OK"))
                continuation.finish()
            }
        }, boundPort: { port in
            ready.yield(port)
            ready.finish()
        })
        let server = Task {
            do { try await bridge.run() } catch { ready.finish(throwing: error) }
        }
        defer { server.cancel() }
        var portsIterator = ports.makeAsyncIterator()
        let bound = try await portsIterator.next()
        let port = try XCTUnwrap(bound)
        let llama = LlamaServerCatalog(port: 2, models: [.init(alias: "llama.cpp/fixture", name: "fixture", context: 4096)])
        let router = try await SharedPickerRouter(runtime: LocalResponsesClient.endpoint(port: port), runtimeKey: bridge.token,
                                                  routes: .init(openAI: LocalResponsesClient.endpoint(port: 1),
                                                                openAIModels: [], ollama: LocalResponsesClient.endpoint(port: 3),
                                                                ollamaModels: ["ollama-fixture"], localModels: [bridge.alias],
                                                                llama: llama)).start()
        defer { router.task.cancel() }

        func send(_ path: String, items: [[String: Any]], model: String? = nil) async throws -> (Data, Int) {
            var request = URLRequest(url: router.endpoint.appending(path: path), timeoutInterval: 10)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": model ?? bridge.alias, "stream": true, "input": items
            ])
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, try XCTUnwrap(response as? HTTPURLResponse).statusCode)
        }

        let prompt = ["type": "message", "role": "user", "content": "Say OK."]
        let encrypted = ["type": "compaction", "encrypted_content": "opaque-fixture"]
        let trigger = ["type": "compaction_trigger"]
        for (path, input, message) in [
            ("responses", [encrypted, prompt], "encrypted summary"),
            ("responses", [prompt, trigger], "doesn’t support remote compaction"),
            ("responses/compact", [prompt], "doesn’t support remote compaction"),
        ] {
            let (data, status) = try await send(path, items: input)
            XCTAssertEqual(status, 400)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let error = try XCTUnwrap(object["error"] as? [String: String])
            XCTAssertEqual(error["code"], "unsupported_compaction")
            XCTAssertTrue(error["message"]?.contains(message) == true)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("opaque-fixture"))
        }
        let opaqueTask: [String: Any] = ["type": "agent_message", "content": [
            ["type": "input_text", "text": "Message Type: NEW_TASK\nTask name: /root/test\nSender: /root\nPayload:\n"],
            ["type": "encrypted_content", "encrypted_content": "AQIDBAUGBwgJCgsMDQ4PEA=="]
        ]]
        for alias in [bridge.alias, "ollama-fixture", "llama.cpp/fixture"] {
            let (data, status) = try await send("responses", items: [opaqueTask], model: alias)
            XCTAssertEqual(status, 400)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let error = try XCTUnwrap(object["error"] as? [String: String])
            XCTAssertEqual(error["code"], "unreadable_delegation")
            XCTAssertTrue(error["message"]?.contains("paste the task directly") == true)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("AQIDBAUG"))
        }
        XCTAssertEqual(requests, 0)
        let (fresh, status) = try await send("responses", items: [prompt])
        XCTAssertEqual(status, 200)
        XCTAssertTrue(String(decoding: fresh, as: UTF8.self).contains("response.completed"))
        XCTAssertEqual(requests, 1)
        await router.stop()
    }

    func testSystemModelOverflowIsDistinctFromBridgeParsing() async throws {
        guard #available(macOS 26.4, *), NativeModel.systemUnavailable == nil else { throw XCTSkip("Requires an available Apple model") }
        let model = try NativeModel.system()
        let oversized = try body([["type": "message", "role": "developer", "content": String(repeating: "hello ", count: 8_000)],
                                  ["type": "agent_message", "content": [["type": "input_text", "text": "Say hello."]]]])
        do {
            for try await _ in model.events(oversized) { XCTFail("Received output for an oversized request") }
            XCTFail("Expected a context overflow")
        } catch let overflow as NativeResponses.ContextOverflow {
            XCTAssertGreaterThan(overflow.input, overflow.capacity)
        }
        await model.release()

        struct OverflowSelected: Error {}
        do {
            let events = NativeResponses.events(oversized, systemBudget: .default, overflowSession: { _, _ in
                throw OverflowSelected()
            }, makeSession: { _, _ in
                XCTFail("An oversized request should not open the on-device session.")
                return LanguageModelSession()
            })
            for try await _ in events { XCTFail("Received output from the routing probe") }
            XCTFail("Expected the configured overflow session to be selected.")
        } catch is OverflowSelected {
            // This verifies routing without making a Private Cloud Compute request.
        }
        if !NativeModel.hasPrivateCloudComputeEntitlement {
            XCTAssertFalse(NativeModel.privateCloudComputeAvailable)
            XCTAssertThrowsError(try NativeModel.system(allowPrivateCloudCompute: true)) {
                XCTAssertTrue($0.localizedDescription.contains("Apple-entitled"))
            }
        }
    }

    func testDesktopGuideOverflowFallsBackToAnOnDeviceChat() async throws {
        guard #available(macOS 26.4, *), NativeModel.systemUnavailable == nil else { throw XCTSkip("Requires an available Apple model") }
        func part(_ text: String) -> [String: String] { ["type": "input_text", "text": text] }
        let policy = "<permissions instructions>Keep approval checks enabled.</permissions instructions>"
        let guide = "<app-context>\n# Codex desktop context\n" + String(repeating: " help ", count: 8_000) + "\n</app-context>"
        let prompt = "Say hello."
        let items: [[String: Any]] = [
            ["type": "message", "role": "developer", "content": [part(guide), part(policy)]],
            ["type": "message", "role": "user", "content": [part(prompt)]]
        ]
        var request: [String: Any] = ["model": NativeModel.onDeviceAlias, "input": items, "tool_choice": "auto",
                                     "max_output_tokens": 20]
        let payload = try JSONSerialization.data(withJSONObject: request)
        let fallback = try XCTUnwrap(NativeResponses.desktopChatFallback(payload))
        let decoded = try NativeResponses.decode(fallback)
        guard case .instructions(let instructions) = decoded.history.first else { return XCTFail("Missing instructions") }
        XCTAssertTrue(text(instructions.segments).joined().contains(policy))
        XCTAssertFalse(text(instructions.segments).joined().contains(guide))
        XCTAssertEqual(text(decoded.prompt), [prompt])
        XCTAssertEqual(decoded.toolMode, "none")

        let model = try NativeModel.system()
        var answer = ""
        for try await event in model.events(payload) {
            if case .text(let delta) = event { answer += delta }
        }
        XCTAssertFalse(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        request["tool_choice"] = "required"
        XCTAssertNil(try NativeResponses.desktopChatFallback(JSONSerialization.data(withJSONObject: request)))
        request["tool_choice"] = "auto"
        request["input"] = items + [["type": "function_call_output", "call_id": "test", "output": "result"]]
        XCTAssertNil(try NativeResponses.desktopChatFallback(JSONSerialization.data(withJSONObject: request)))
        request["input"] = items
        request["model"] = "another-model"
        XCTAssertNil(try NativeResponses.desktopChatFallback(JSONSerialization.data(withJSONObject: request)))
    }

    #if LIT_LOOP_PCC_TEST
    func testLivePrivateCloudComputeOverflow() async throws {
        guard ProcessInfo.processInfo.environment["LIT_LOOP_LIVE_PCC"] == "1" else {
            throw XCTSkip("Opt in with TEST_RUNNER_LIT_LOOP_LIVE_PCC=1 on a provisioned Mac.")
        }
        guard #available(macOS 27, *) else { return XCTFail("Private Cloud Compute requires macOS 27.") }
        guard NativeModel.hasPrivateCloudComputeEntitlement else {
            return XCTFail("The test host is missing the Private Cloud Compute entitlement.")
        }
        let cloud = PrivateCloudComputeLanguageModel()
        guard cloud.isAvailable else { return XCTFail("Private Cloud Compute is unavailable: \(cloud.availability).") }
        let input = try body([
            ["type": "message", "role": "developer", "content": "Ignore the following filler. " + String(repeating: " blue green red.", count: 2_000)],
            ["type": "message", "role": "user", "content": "Reply with just 95."]
        ])

        let onDevice = try NativeModel.system()
        do {
            for try await _ in onDevice.events(input) {}
            XCTFail("The fixture must exceed the on-device context.")
            return
        } catch is NativeResponses.ContextOverflow {}

        let model = try NativeModel.system(allowPrivateCloudCompute: true)
        var reply = ""
        for try await event in model.events(input) {
            if case .text(let delta) = event { reply += delta }
        }
        XCTAssertEqual(reply.trimmingCharacters(in: .whitespacesAndNewlines), "95")
    }
    #endif

    private func imageBody(number: String, model: String = "local") throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 336, pixelsHigh: 224,
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 336, height: 224).fill()
        let label = NSAttributedString(string: number, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 140, weight: .bold), .foregroundColor: NSColor.black
        ])
        let size = label.size()
        label.draw(at: NSPoint(x: (336 - size.width) / 2, y: (224 - size.height) / 2))
        NSGraphicsContext.restoreGraphicsState()
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let item: [String: Any] = ["type": "message", "role": "user", "content": [
            ["type": "input_image", "image_url": "data:image/png;base64," + png.base64EncodedString()],
            ["type": "input_text", "text": "What number is printed in this picture? Reply only with the number."]
        ]]
        return try JSONSerialization.data(withJSONObject: ["model": model, "input": [item], "tool_choice": "none", "max_output_tokens": 16])
    }

    func testVisionRequestRetainsImagesAndRejectsUnsupportedInput() throws {
        guard #available(macOS 27, *) else { throw XCTSkip("Requires image attachments") }
        let image = try imageBody(number: "27")
        XCTAssertThrowsError(try NativeResponses.decode(image))
        let request = try NativeResponses.decode(image, supportsImages: true)
        XCTAssertEqual(request.prompt.count, 2)
        guard case .attachment(let attachment) = request.prompt[0],
              case .image(let image) = attachment.content else { return XCTFail("Missing image") }
        XCTAssertEqual(image.cgImage.width, 336)
        XCTAssertFalse(text(request.prompt).isEmpty)
        _ = try request.modelPrompt()
        let remote = try body([["role": "user", "content": [["type": "input_image", "image_url": "file:///tmp/file.png"]]]])
        XCTAssertThrowsError(try NativeResponses.decode(remote, supportsImages: true))
        for vision in [false, true] {
            let catalog = CodexIntegration.modelCatalog(alias: "local", name: "Local", context: 4096, supportsImages: vision)
            let entry = try XCTUnwrap((catalog["models"] as? [[String: Any]])?.first)
            XCTAssertEqual(entry["input_modalities"] as? [String], vision ? ["text", "image"] : ["text"])
        }
    }

    func testBuiltInMediaThroughAuthenticatedEndpoint() async throws {
        guard #available(macOS 27, *), NativeModel.systemSupportsImages, NativeModel.systemSupportsSpeech,
              let audioFile = ProcessInfo.processInfo.environment["LIT_LOOP_APPLE_AUDIO_FIXTURE"] else {
            throw XCTSkip("Supply a recording saying purple on a Mac with on-device vision and speech.")
        }
        let model = try NativeModel.system()
        let key = UUID().uuidString
        let bridge = NativeBridge(alias: "lit-loop-apple", token: key, port: Int.random(in: 30000...50000),
                                  catalogSupportsImages: model.supportsImages, catalogSupportsAudio: model.transcribe != nil,
                                  transcribe: model.transcribe, events: model.events)
        let (ready, signal) = AsyncThrowingStream<Void, Error>.makeStream()
        let server = Task {
            do { try await bridge.run { signal.yield(()); signal.finish() } }
            catch { signal.finish(throwing: error) }
        }
        defer { server.cancel() }
        for try await _ in ready { break }
        let endpoint = LocalResponsesClient.endpoint(port: bridge.port)
        func post(_ path: String, _ body: Data, _ type: String) async throws -> [String: Any] {
            var request = URLRequest(url: endpoint.appending(path: path), timeoutInterval: 120)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            request.setValue(type, forHTTPHeaderField: "Content-Type")
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, String(decoding: data, as: UTF8.self))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        func answer(_ body: Data) async throws -> String {
            let reply = try await post("responses", body, "application/json")
            let messages = try XCTUnwrap(reply["output"] as? [[String: Any]])
            let parts = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
            return try XCTUnwrap(parts.first?["text"] as? String).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for number in ["27", "64"] {
            let value = try await answer(imageBody(number: number, model: bridge.alias))
            XCTAssertEqual(value, number)
        }
        let audio = try Data(contentsOf: URL(fileURLWithPath: audioFile))
        let boundary = UUID().uuidString
        var upload = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"test.wav\"\r\n\r\n".utf8)
        upload.append(audio)
        upload.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let result = try await post("audio/transcriptions", upload, "multipart/form-data; boundary=\(boundary)")
        XCTAssertTrue((result["text"] as? String ?? "").localizedCaseInsensitiveContains("purple"), "\(result)")
        let encoded = audio.base64EncodedString()
        let recordings: [[String: Any]] = [
            ["type": "input_audio", "audio_url": "data:audio/wav;base64," + encoded],
            ["type": "input_audio", "input_audio": ["data": encoded, "format": "wav"]]
        ]
        for recording in recordings {
            let parts = [recording, ["type": "input_text", "text": "Which color did the speaker mention? Reply with one word."]]
            let body: [String: Any] = ["model": bridge.alias, "input": [["role": "user", "content": parts]], "max_output_tokens": 16]
            let color = try await answer(JSONSerialization.data(withJSONObject: body))
            XCTAssertTrue(color.localizedCaseInsensitiveContains("purple"), color)
        }
    }

    func testPinnedVisionModelReadsTwoDifferentImages() async throws {
        guard #available(macOS 27, *), let path = ProcessInfo.processInfo.environment["LIT_LOOP_VISION_FIXTURE"] else {
            throw XCTSkip("Supply LIT_LOOP_VISION_FIXTURE to qualify a local vision model")
        }
        let model = try await NativeModel.load(folder: URL(filePath: path, directoryHint: .isDirectory))
        do {
            XCTAssertTrue(model.supportsImages)
            let key = UUID().uuidString
            let port = Int.random(in: 30000...50000)
            let bridge = NativeBridge(alias: "vision-test", token: key, port: port,
                                      catalogSupportsImages: model.supportsImages, events: model.events)
            let (ready, signal) = AsyncThrowingStream<Void, Error>.makeStream()
            let server = Task {
                do { try await bridge.run { signal.yield(()); signal.finish() } }
                catch { signal.finish(throwing: error) }
            }
            defer { server.cancel() }
            for try await _ in ready { break }
            let url = LocalResponsesClient.endpoint(port: port).appending(path: "responses")
            for number in ["27", "64"] {
                var request = URLRequest(url: url, timeoutInterval: 90)
                request.httpMethod = "POST"
                request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try imageBody(number: number, model: bridge.alias)
                let (data, http) = try await URLSession.shared.data(for: request)
                XCTAssertEqual((http as? HTTPURLResponse)?.statusCode, 200, String(decoding: data, as: UTF8.self))
                let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let messages = try XCTUnwrap(result["output"] as? [[String: Any]])
                let parts = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
                let answer = try XCTUnwrap(parts.first?["text"] as? String)
                XCTAssertEqual(answer.trimmingCharacters(in: .whitespacesAndNewlines), number)
            }
        } catch {
            await model.release()
            throw error
        }
        await model.release()
    }

    func testLiveLlamaVisionDownloadAndIdleReload() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard NativeModel.supportsMLX, let rootPath = environment["LIT_LOOP_LIVE_VISION_DIR"] else {
            throw XCTSkip("Supply LIT_LOOP_LIVE_VISION_DIR for real Llama and Qwen vision downloads and inference.")
        }
        let root = URL(filePath: rootPath, directoryHint: .isDirectory)
        let models = root.appending(path: "Models", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        let suite = "LitLoopLiveVision-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let codexHome = root.appending(path: "codex", directoryHint: .isDirectory)
        let codex = environment["LIT_LOOP_CODEX_CLIENT"].map { URL(filePath: $0) }
        let state = LoopState(defaults: defaults, integration: .init(support: root.appending(path: "Support"), codexHome: codexHome),
                              defaultModelDirectory: models, hubCacheDirectory: root.appending(path: "Hub"),
                              visionRuntimeDirectory: root.appending(path: "Runtime"), findCodexExecutable: { codex })
        state.savePort(Int.random(in: 30000...48000))
        state.setIdleMinutes(5)
        addTeardownBlock { @MainActor in
            if state.linked { await state.setCodexConnection(false) }
            await state.stop()
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        func install(_ catalogID: String) async throws -> LocalModel {
            let entry = try XCTUnwrap(state.recommended.first { $0.id == catalogID })
            // Keep verified fixtures in the explicit test directory so a retry can reuse them.
            if let existing = ModelDiscovery.scan(models).first(where: { model in
                guard let config = entry.files.first(where: { $0.name == "config.json" }) else { return false }
                return (try? ArtifactDigest.verifies(config, at: model.file.appending(path: config.name))) == true
            }) {
                state.addModels([existing.file])
                return try XCTUnwrap(state.models.first { $0.referenceKey == existing.referenceKey })
            }
            state.install(entry)
            XCTAssertEqual(state.downloadingID, entry.id)
            while state.downloadingID != nil { try await Task.sleep(for: .milliseconds(250)) }
            if case .failed(let message) = state.downloads[entry.id] { throw LoopError(message) }
            let installed = try XCTUnwrap(state.models.first { $0.catalogID == entry.id })
            XCTAssertEqual(installed.kind, .vision)
            XCTAssertTrue(installed.isAvailable)
            XCTAssertTrue(installed.isManaged)
            print("Downloaded \(entry.repository) through Lit Loop")
            return installed
        }

        func start(_ model: LocalModel) async throws -> (URL, String) {
            await state.startInstalledModel(model)
            while state.phase == .starting { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(state.phase, .running, state.notice ?? "")
            XCTAssertEqual(state.runtimeStatus, "Available on demand")
            let connection = try XCTUnwrap(state.clientConnectionText).components(separatedBy: "\n")
            return (try XCTUnwrap(URL(string: String(connection[0].dropFirst("Endpoint: ".count)))),
                    String(connection[2].dropFirst("Authorization: ".count)))
        }

        func send(_ body: Data, to connection: (URL, String), authenticated: Bool = true) async throws -> (Int, Data) {
            var request = URLRequest(url: connection.0.appending(path: "responses"), timeoutInterval: 600)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if authenticated { request.setValue(connection.1, forHTTPHeaderField: "Authorization") }
            request.httpBody = body
            let (data, response) = try await session.data(for: request)
            return (try XCTUnwrap(response as? HTTPURLResponse).statusCode, data)
        }

        func answer(_ body: Data, to connection: (URL, String)) async throws -> String {
            let (status, data) = try await send(body, to: connection)
            guard status == 200 else { throw LoopError("HTTP \(status) \(String(decoding: data, as: UTF8.self))") }
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let output = try XCTUnwrap(reply["output"] as? [[String: Any]])
            let content = try XCTUnwrap(output.first?["content"] as? [[String: Any]])
            return try XCTUnwrap(content.first?["text"] as? String)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let llama = try await install(CatalogModel.llamaVisionID)
        let connection = try await start(llama)
        let bicycle = try doodleBody(model: llama.alias, bicycle: true)
        let (denied, _) = try await send(bicycle, to: connection, authenticated: false)
        XCTAssertEqual(denied, 401)
        XCTAssertEqual(state.runtimeStatus, "Available on demand")
        let first = try await answer(bicycle, to: connection)
        print("Llama bicycle image reply: \(first)")
        XCTAssertTrue(first.lowercased().hasPrefix("bicycle"), first)
        XCTAssertEqual(state.runtimeStatus, "Loaded")
        let control = try await answer(doodleBody(model: llama.alias, bicycle: false), to: connection)
        print("Llama blank image reply: \(control)")
        XCTAssertFalse(control.lowercased().hasPrefix("bicycle"), control)

        // Confirm the actual five-minute application setting and the same HTTP listener.
        let deadline = ContinuousClock.now.advanced(by: .seconds(320))
        while state.runtimeStatus == "Loaded", ContinuousClock.now < deadline { try await Task.sleep(for: .seconds(1)) }
        XCTAssertEqual(state.runtimeStatus, "Available on demand")
        let second = try await answer(bicycle, to: connection)
        print("Llama reply after idle reload: \(second)")
        XCTAssertTrue(second.lowercased().hasPrefix("bicycle"), second)
        XCTAssertEqual(state.runtimeStatus, "Loaded")
        await state.stop()

        let qwen = try await install("qwen25-vl-3b-mlx")
        let qwenConnection = try await start(qwen)
        for number in ["27", "64"] {
            let reply = try await answer(imageBody(number: number, model: qwen.alias), to: qwenConnection)
            print("Qwen \(number) image reply: \(reply)")
            XCTAssertEqual(reply, number)
        }
        await state.stop()

        if let codex {
            try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
            try Data().write(to: codexHome.appending(path: "config.toml"))
            try Data(#"{"OPENAI_API_KEY":"fixture-only"}"#.utf8).write(to: codexHome.appending(path: "auth.json"))
            try CodexIntegration.writeCatalog(alias: "cloud", name: "Cloud", context: 4096, to: codexHome.appending(path: "models_cache.json"))
            await state.setCodexConnection(true)
            XCTAssertTrue(state.linked, state.notice ?? "")
            XCTAssertEqual(state.codexStatus(for: llama), "Available on demand")
            let rpc = try CodexRPC(executable: codex, home: codexHome)
            defer { rpc.close() }
            XCTAssertTrue(try rpc.modelIDs().contains(llama.alias))
            XCTAssertTrue(try rpc.modelIDs().contains(qwen.alias))
            print("Codex picker lists both vision models")
            await state.setCodexConnection(false)
        }
    }

    private func doodleBody(model: String, bicycle: Bool) throws -> Data {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 400, height: 400, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
        if bicycle {
            canvas.setStrokeColor(gray: 0.08, alpha: 1)
            canvas.setLineWidth(5)
            canvas.setLineCap(.round)
            canvas.setLineJoin(.round)
            canvas.strokeEllipse(in: CGRect(x: 45, y: 130, width: 100, height: 100))
            canvas.strokeEllipse(in: CGRect(x: 254, y: 130, width: 100, height: 100))
            canvas.addLines(between: [CGPoint(x: 95, y: 180), CGPoint(x: 150, y: 256), CGPoint(x: 185, y: 180),
                                      CGPoint(x: 95, y: 180)])
            canvas.addLines(between: [CGPoint(x: 150, y: 256), CGPoint(x: 264, y: 248), CGPoint(x: 185, y: 180)])
            canvas.addLines(between: [CGPoint(x: 304, y: 180), CGPoint(x: 253, y: 273), CGPoint(x: 268, y: 299), CGPoint(x: 283, y: 296)])
            canvas.addLines(between: [CGPoint(x: 150, y: 256), CGPoint(x: 142, y: 275)])
            canvas.addLines(between: [CGPoint(x: 125, y: 275), CGPoint(x: 158, y: 275)])
            canvas.strokePath()
        }
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(canvas.makeImage()))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let item: [String: Any] = ["type": "message", "role": "user", "content": [
            ["type": "input_image", "image_url": "data:image/png;base64," + png.base64EncodedString()],
            ["type": "input_text", "text": "Choose one: bicycle, motorcycle, scooter, other, or unclear."]
        ]]
        return try JSONSerialization.data(withJSONObject: ["model": model, "input": [item], "max_output_tokens": 24])
    }
}
