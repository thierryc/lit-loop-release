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
            return try NativeResponses.prepareDelegations(in: options, original: data)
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
    }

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
}
