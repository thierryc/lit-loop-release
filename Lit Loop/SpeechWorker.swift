import Darwin
import Foundation

@MainActor
private final class SpeechWorker {
    let folder: URL
    private var process: Process?
    private var input: FileHandle?
    private var outputTask: Task<Void, Never>?
    private var pending: CheckedContinuation<String, Error>?
    private var pendingID: UUID?
    private var ready = false

    init(folder: URL) { self.folder = folder }

    func start() async throws {
        try Task.checkCancellation()
        guard !ready else { return }
        guard process == nil else { throw LoopError("The transcriber is loading.") }
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/LitTranscriber.app/Contents/MacOS/LitTranscriber")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw LoopError("The bundled speech transcriber is missing. Reinstall Lit Loop.")
        }
        let child = Process(), incoming = Pipe(), outgoing = Pipe()
        guard fcntl(incoming.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(.EIO)
        }
        child.executableURL = helper
        child.arguments = [folder.path]
        child.standardInput = incoming
        child.standardOutput = outgoing
        try child.run()
        outgoing.fileHandleForWriting.closeFile()
        incoming.fileHandleForReading.closeFile()
        process = child
        input = incoming.fileHandleForWriting
        outputTask = Task { [weak self] in
            do {
                for try await line in outgoing.fileHandleForReading.bytes.lines where line.hasPrefix("LIT ") {
                    let reply = try JSONDecoder().decode([String: String].self, from: Data(line.dropFirst(4).utf8))
                    guard let self, self.process === child else { return }
                    let response = self.pending
                    self.pending = nil
                    self.pendingID = nil
                    if let error = reply["error"] { response?.resume(throwing: LoopError(error)) }
                    else { response?.resume(returning: reply["text"] ?? reply["status"] ?? "") }
                }
            } catch {}
            guard let self, self.process === child else { return }
            self.stop(error: LoopError("The speech transcriber exited before completing the request."))
        }
        do {
            let result = try await waitForReply()
            guard result == "ready" else { throw LoopError("The speech transcriber could not load the model.") }
            ready = true
        } catch { stop(); throw error }
    }

    func transcribe(_ url: URL, language: String?) async throws -> String {
        if !ready { try await start() }
        try Task.checkCancellation()
        guard pending == nil else { throw LoopError("A transcription is already running.") }
        struct Request: Encodable { let file: URL; let language: String? }
        var data = try JSONEncoder().encode(Request(file: url, language: language))
        data.append(10)
        return try await waitForReply(request: data)
    }

    private func waitForReply(request: Data? = nil) async throws -> String {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                do {
                    try Task.checkCancellation()
                    if let request { try input?.write(contentsOf: request) }
                    pendingID = id
                    pending = continuation
                } catch {
                    stop(error: error)
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { @MainActor in if self.pendingID == id { self.stop() } }
        }
    }

    func stop(error: Error = CancellationError()) {
        let child = process
        process = nil
        ready = false
        pending?.resume(throwing: error)
        pending = nil
        pendingID = nil
        if child?.isRunning == true { child?.terminate() }
        try? input?.close()
        input = nil
        outputTask?.cancel()
        outputTask = nil
    }
}

extension NativeModel {
    static func speech(folder: URL) async throws -> Self {
        guard try MLXModelKind.detect(folder: folder) == .audio else {
            throw LoopError("Choose a Whisper model for audio transcription.")
        }
        let worker = SpeechWorker(folder: folder)
        try await worker.start()
        return Self(transcribe: { try await worker.transcribe($0, language: $1) }, context: 0, respond: { _ in throw LoopError("Use Transcribe File with this model.") },
                    events: { _ in AsyncThrowingStream { $0.finish(throwing: LoopError("Use /v1/audio/transcriptions with this model.")) } },
                    release: { worker.stop() })
    }
}
