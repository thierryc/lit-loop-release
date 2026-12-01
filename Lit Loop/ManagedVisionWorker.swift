import Darwin
import Foundation
import FoundationModels
import ImageIO
import UniformTypeIdentifiers

@available(macOS 27, *)
@MainActor
final class ManagedVisionWorker {
    private struct Reply: Decodable {
        let status: String?
        let text: String?
        let error: String?
    }

    private let process = Process()
    private let incoming = Pipe()
    private let outgoing = Pipe()
    private let exited: Task<Void, Never>
    private let scratch: URL
    private let logURL: URL
    private var reader: Task<Void, Never>?
    private var pending: AsyncThrowingStream<NativeEvent, Error>.Continuation?
    private var requestFile: URL?
    private var ready = false
    private var stopping = false

    var isUsable: Bool { ready && process.isRunning && !stopping }

    init(folder: URL, runtimeDirectory: URL, context: Int) throws {
        guard ProcessInfo.processInfo.physicalMemory >= CatalogModel.llamaVisionMinimumMemory else {
            throw LoopError("Llama 3.2 Vision 11B needs a Mac with at least 16 GB of unified memory. Choose Qwen2.5 VL 3B on Macs with less memory.")
        }
        let versions = ["3.12", "3.13", "3.11", "3.14"]
        let candidates = versions.flatMap { version in
            ["/opt/homebrew/bin/python\(version)",
             "/Library/Frameworks/Python.framework/Versions/\(version)/bin/python\(version)",
             "/usr/local/bin/python\(version)"]
        }
        guard let python = LoopPaths.executable(in: candidates) else {
            throw LoopError("Install Python 3.11–3.14 for Apple silicon from python.org or Homebrew, then retry the request.")
        }
        guard let script = Bundle.main.url(forResource: "mllama-worker", withExtension: "py") else {
            throw LoopError("The bundled Llama vision worker is missing. Reinstall Lit Loop.")
        }
        let scratch = FileManager.default.temporaryDirectory.appending(path: "lit-loop-vision-\(UUID())", directoryHint: .isDirectory)
        logURL = runtimeDirectory.appending(path: "mllama-worker.log")
        self.scratch = scratch
        guard fcntl(incoming.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw POSIXError(.EIO) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let (exited, notify) = AsyncStream<Void>.makeStream()
        self.exited = Task { for await _ in exited {} }
        do {
            let log = try LoopPaths.openLog(logURL)
            defer { try? log.close() }
            process.executableURL = python
            process.arguments = ["-I", script.path, "install", runtimeDirectory.path, folder.path, String(context)]
            process.standardInput = incoming
            process.standardOutput = outgoing
            process.standardError = log
            process.terminationHandler = { _ in notify.finish() }
            try process.run()
        } catch {
            notify.finish()
            try? FileManager.default.removeItem(at: scratch)
            throw LoopError("Could not start the Llama vision worker. Check the Python installation and retry. \(error.localizedDescription)")
        }
        try? incoming.fileHandleForReading.close()
        try? outgoing.fileHandleForWriting.close()
    }

    func waitUntilReady() async throws {
        let (stream, completion) = AsyncThrowingStream<NativeEvent, Error>.makeStream()
        pending = completion
        reader = Task { [weak self, output = outgoing.fileHandleForReading] in
            do {
                for try await line in output.bytes.lines {
                    guard let self, !self.stopping else { return }
                    let reply = try JSONDecoder().decode(Reply.self, from: Data(line.utf8))
                    if let error = reply.error {
                        let details = self.ready ? error : error + " Log: " + self.logURL.path
                        self.finish(throwing: LoopError(details))
                    } else if let text = reply.text {
                        self.pending?.yield(.text(text))
                    } else if reply.status == "ready" || reply.status == "done" {
                        self.ready = true
                        self.finish()
                    }
                }
            } catch {
                guard let self, !self.stopping else { return }
                self.ready = false
                self.finish(throwing: LoopError("The Llama vision worker stopped responding. Retry the request. Log: \(self.logURL.path)"))
            }
            guard let self, !self.stopping else { return }
            await self.exited.value
            guard !self.stopping else { return }
            self.ready = false
            let wasKilled = self.process.terminationReason == .uncaughtSignal && self.process.terminationStatus == SIGKILL
            let recovery = wasKilled ? "Close memory-intensive apps and retry, or choose a smaller model." : "Check the MLX-VLM log and retry."
            self.finish(throwing: LoopError("The Llama vision worker exited. \(recovery) Log: \(self.logURL.path)"))
        }
        for try await _ in stream {}
        try Task.checkCancellation()
        guard isUsable else { throw LoopError("The Llama vision worker did not load. Check \(logURL.path) and retry.") }
    }

    func events(_ data: Data) -> AsyncThrowingStream<NativeEvent, Error> {
        let (events, completion) = AsyncThrowingStream<NativeEvent, Error>.makeStream()
        guard isUsable, pending == nil else {
            completion.finish(throwing: LoopError("The Llama vision worker is unavailable. Retry the request."))
            return events
        }
        do {
            let request = try Self.request(data)
            let file = scratch.appending(path: UUID().uuidString + ".json")
            requestFile = file
            try request.write(to: file, options: [.withoutOverwriting])
            pending = completion
            var message = try JSONEncoder().encode(file.path)
            message.append(10)
            try incoming.fileHandleForWriting.write(contentsOf: message)
        } catch {
            // A failed pipe write invalidates the worker. The model runtime will release it.
            if pending != nil {
                ready = false
                finish(throwing: LoopError("Could not reach the Llama vision worker. Retry the request. Log: \(logURL.path)"))
            } else {
                finish()
                completion.finish(throwing: error)
            }
        }
        return events
    }

    private func finish(throwing error: Error? = nil) {
        if let file = requestFile { try? FileManager.default.removeItem(at: file) }
        requestFile = nil
        pending?.finish(throwing: error)
        pending = nil
    }

    func stop() async {
        guard !stopping else { return }
        stopping = true
        ready = false
        if process.isRunning { process.terminate() }
        let killIfStuck = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        await exited.value
        killIfStuck.cancel()
        finish(throwing: CancellationError())
        reader?.cancel()
        try? incoming.fileHandleForWriting.close()
        try? outgoing.fileHandleForReading.close()
        try? FileManager.default.removeItem(at: scratch)
    }

    private static func request(_ data: Data) throws -> Data {
        let input = try NativeResponses.decode(data, supportsImages: true)
        guard input.toolMode != "required" else { throw LoopError("Llama 3.2 Vision accepts text and images. Set tool_choice to auto or none.") }
        var imageCount = 0
        func message(_ role: String, _ segments: [Transcript.Segment]) throws -> [String: Any] {
            let content: [[String: String]] = try segments.map { segment in
                if case .text(let text) = segment { return ["type": "text", "text": text.content] }
                guard case .attachment(let item) = segment, case .image(let image) = item.content else {
                    throw LoopError("Llama 3.2 Vision accepts text and inline images.")
                }
                imageCount += 1
                guard imageCount == 1 else { throw LoopError("Llama 3.2 Vision accepts one image per request. Remove extra images from the conversation history.") }
                let bytes = NSMutableData()
                guard let encoder = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil) else {
                    throw LoopError("Could not prepare the inline image.")
                }
                CGImageDestinationAddImage(encoder, image.cgImage, nil)
                guard CGImageDestinationFinalize(encoder) else { throw LoopError("Could not prepare the inline image.") }
                return ["type": "image", "image": (bytes as Data).base64EncodedString()]
            }
            return ["role": role, "content": content]
        }
        var messages: [[String: Any]] = []
        for entry in input.history {
            switch entry {
            case .instructions(let item): messages.append(try message("system", item.segments))
            case .prompt(let item): messages.append(try message("user", item.segments))
            case .response(let item): messages.append(try message("assistant", item.segments))
            default: throw LoopError("Llama 3.2 Vision cannot continue a conversation with tool calls. Start a new chat or remove tool calls from the request.")
            }
        }
        messages.append(try message("user", input.prompt))
        var request: [String: Any] = ["messages": messages]
        if let limit = input.maximumResponseTokens {
            guard limit > 0 else { throw LoopError("max_output_tokens must be positive.") }
            request["maximumTokens"] = limit
        }
        return try JSONSerialization.data(withJSONObject: request)
    }
}
