import AVFoundation
import Foundation
import XCTest
@testable import Lit_Loop

@MainActor
final class ModelRuntimeTests: XCTestCase {
    func testIdleReleaseWaitsForStreamAndCoalescesNextLoad() async throws {
        let (parts, writer) = AsyncThrowingStream<NativeEvent, Error>.makeStream()
        var loads = 0, releases = 0
        let model = NativeModel(context: 4096, respond: { $0 }, events: { _ in parts }, release: { releases += 1 })
        let runtime = ModelRuntime(descriptor: .init(alias: "a", name: "First", context: 4096), queue: MLXRequestQueue(), idleDelay: .milliseconds(70)) {
            loads += 1
            try await Task.sleep(for: .milliseconds(40))
            return model
        }
        XCTAssertFalse(runtime.isResident)
        XCTAssertEqual(loads, 0)
        let response = Task { for try await _ in runtime.events(Data()) {} }
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(releases, 0)
        writer.yield(.text("done"))
        writer.finish()
        try await response.value
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(releases, 1)
        XCTAssertFalse(runtime.isResident)
        let first = Task { try await runtime.respond("A") }
        let second = Task { try await runtime.respond("B") }
        let a = try await first.value, b = try await second.value
        XCTAssertEqual([a,b], ["A","B"])
        XCTAssertEqual(loads, 2)
        await runtime.close()
        XCTAssertEqual(releases, 2)
        do {
            _ = try await runtime.respond("After Stop")
            XCTFail("A stopped runtime accepted a request")
        } catch is CancellationError {}
        XCTAssertEqual(loads, 2)
        XCTAssertFalse(runtime.isResident)
    }

    func testLibraryListsColdModelsAndSwitchesAfterAnActiveStream() async throws {
        let queue = MLXRequestQueue()
        let library = ServingLibrary()
        let (chunks, writer) = AsyncThrowingStream<NativeEvent, Error>.makeStream()
        var loads: [String] = []
        var releases: [String] = []
        for alias in ["a", "b"] {
            let descriptor = LocalModelDescriptor(alias: alias, name: alias, context: 4096)
            let runtime = ModelRuntime(descriptor: descriptor, queue: queue, idleDelay: nil) {
                loads.append(alias)
                return NativeModel(context: 4096, respond: { _ in alias }, events: { _ in chunks }, release: { releases.append(alias) })
            }
            library.entries.append(.init(descriptor: descriptor, runtime: runtime))
        }
        let a = try XCTUnwrap(library.entry("a")?.runtime)
        let b = try XCTUnwrap(library.entry("b")?.runtime)
        let (ports, ready) = AsyncThrowingStream<Int, Error>.makeStream()
        let bridge = NativeBridge(alias: "a", token: "test", port: 0, events: a.events,
                                  library: library, boundPort: { ready.yield($0); ready.finish() })
        let listener = Task {
            do { try await bridge.run() } catch { ready.finish(throwing: error) }
        }
        defer { listener.cancel() }
        var iterator = ports.makeAsyncIterator()
        let port = try await iterator.next()
        let endpoint = LocalResponsesClient.endpoint(port: try XCTUnwrap(port))
        for (url, key, id) in [(endpoint.appending(path: "models"), "data", "id"), (CodexIntegration.catalogURL(for: endpoint), "models", "slug")] {
            var request = URLRequest(url: url)
            request.setValue("Bearer test", forHTTPHeaderField: "Authorization")
            let (data, _) = try await URLSession.shared.data(for: request)
            let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual((decoded[key] as? [[String: Any]])?.compactMap { $0[id] as? String }, ["a", "b"])
        }
        XCTAssertTrue(loads.isEmpty)
        let first = Task { for try await _ in a.events(Data()) {} }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !a.isResident && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(a.isResident)
        let cancelled = Task { try await b.respond("cancel") }
        await Task.yield()
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancelled request ran") } catch is CancellationError {}
        let second = Task { try await b.respond("hello") }
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(loads, ["a"])
        writer.finish()
        try await first.value
        let reply = try await second.value
        XCTAssertEqual(reply, "b")
        XCTAssertEqual(loads, ["a", "b"])
        XCTAssertEqual(releases, ["a"])
        XCTAssertFalse(a.isResident)
        await a.close()
        await b.close()
        listener.cancel()
        await listener.value
    }

    func testBinaryAudioMultipart() throws {
        let b = "Lit123"
        let media = Data([0, 255, 13, 10, 0, 32])
        var upload = Data("--Lit123\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nspeech\r\n--Lit123\r\nContent-Disposition: form-data; name=\"file\"; filename=\"../escape.wav\"\r\n\r\n".utf8)
        upload.append(media)
        upload.append(Data("\r\n--Lit123--\r\n".utf8))
        let decoded = try AudioUpload(contentType: "multipart/form-data; boundary=\"\(b)\"", body: upload)
        XCTAssertEqual(decoded.bytes, media)
        XCTAssertEqual(decoded.model, "speech")
        XCTAssertThrowsError(try AudioUpload(contentType: "application/json", body: media))
    }

    func testStandaloneNetworkInferenceAndAudioCancellation() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["LIT_LOOP_AUDIO_FIXTURE"], let recording = env["LIT_LOOP_AUDIO_RECORDING"] else {
            throw XCTSkip("Supply a Whisper model and the JFK test recording")
        }
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = LoopState(defaults: defaults, integration: .init(support: support, codexHome: support))
        state.addModels([URL(filePath: folder, directoryHint: .isDirectory)])
        state.savePort(Int.random(in: 30000...49000))
        state.setNetworkMode(.lan)
        let whisper = try XCTUnwrap(state.mlxModels.first)
        await state.startInstalledModel(whisper)
        while state.phase == .starting { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(state.phase, .running, state.notice ?? "")
        XCTAssertFalse(state.linked)
        guard let details = state.clientConnectionText?.components(separatedBy: "\n"), details.count == 3 else {
            await state.stop()
            return XCTFail("Missing LAN endpoint")
        }
        addTeardownBlock { @MainActor in await state.stop() }
        let base = try XCTUnwrap(URL(string: String(details[0].dropFirst("Endpoint: ".count))))
        let auth = String(details[2].dropFirst("Authorization: ".count))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, denied) = try await session.data(from: base.appending(path: "models"))
        XCTAssertEqual((denied as? HTTPURLResponse)?.statusCode, 401)
        var foreign = URLRequest(url: base.deletingLastPathComponent().appending(path: "api/codex/v1/models"))
        foreign.setValue(auth, forHTTPHeaderField: "Authorization")
        let (_, absent) = try await session.data(for: foreign)
        XCTAssertEqual((absent as? HTTPURLResponse)?.statusCode, 404)
        var req = URLRequest(url: base.appending(path: "audio/transcriptions"))
        req.httpMethod = "POST"
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=LitTest", forHTTPHeaderField: "Content-Type")
        var body = Data("--LitTest\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nen\r\n--LitTest\r\nContent-Disposition: form-data; name=\"file\"; filename=\"sample.wav\"\r\n\r\n".utf8)
        body.append(try Data(contentsOf: URL(filePath: recording)))
        body.append(Data("\r\n--LitTest--\r\n".utf8))
        req.httpBody = body
        let (data, ok) = try await session.data(for: req)
        XCTAssertEqual((ok as? HTTPURLResponse)?.statusCode, 200, String(decoding: data, as: UTF8.self))
        let transcript = try JSONDecoder().decode([String: String].self, from: data)["text"] ?? ""
        XCTAssertTrue(transcript.localizedCaseInsensitiveContains("country"), transcript)
        let source = try AVAudioFile(forReading: URL(filePath: recording))
        let format = source.processingFormat
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(source.length)))
        try source.read(into: pcm)
        let longer = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: longer) }
        do {
            let joined = try AVAudioFile(forWriting: longer, settings: format.settings)
            for _ in 0..<8 { try joined.write(from: pcm) }
        }
        let task = Task { try await state.transcribe(longer) }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled transcription completed") } catch is CancellationError {}
        let recovered = try await state.transcribe(URL(filePath: recording))
        XCTAssertTrue(recovered.localizedCaseInsensitiveContains("country"), recovered)
        await state.stop()
        XCTAssertEqual(state.phase, .stopped)
        XCTAssertNil(state.clientConnectionText)
        var probe = URLRequest(url: base.appending(path: "models"), timeoutInterval: 3)
        probe.setValue(auth, forHTTPHeaderField: "Authorization")
        do {
            _ = try await session.data(for: probe)
            XCTFail("The stopped endpoint still answered a request")
        } catch let error as URLError {
            XCTAssertTrue([.cannotConnectToHost, .networkConnectionLost].contains(error.code), error.localizedDescription)
        }
        XCTAssertEqual(state.phase, .stopped)
    }
}
