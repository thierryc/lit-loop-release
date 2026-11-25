import AVFAudio
import Foundation
import Speech

@available(macOS 26, *)
enum AppleSpeech {
    static func transcribe(_ url: URL, language: String?) async throws -> String {
        let requested = language.map { Locale(identifier: $0) } ?? .current
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw LoopError("On-device speech recognition is unavailable for \(requested.identifier).")
        }
        let file = try AVAudioFile(forReading: url)
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        if let assets = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await assets.downloadAndInstall()
        }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        return try await withTaskCancellationHandler {
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
            var fragments: [String] = []
            for try await result in transcriber.results where result.isFinal {
                try Task.checkCancellation()
                fragments.append(String(result.text.characters))
            }
            try Task.checkCancellation()
            let transcript = fragments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else { throw LoopError("No speech was recognized in this recording.") }
            return transcript
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    // Accept media supplied with the request. Paths and hosted file IDs are never opened.
    static func transcript(forInlineURL url: String) async throws -> String {
        let formats = ["audio/wav": "wav", "audio/x-wav": "wav", "audio/wave": "wav",
                       "audio/mpeg": "mp3", "audio/mp3": "mp3", "audio/mp4": "m4a", "audio/x-m4a": "m4a",
                       "audio/aac": "aac", "audio/aiff": "aiff", "audio/x-aiff": "aiff", "audio/flac": "flac"]
        guard url.hasPrefix("data:"), let comma = url.firstIndex(of: ","),
              url[..<comma].lowercased().hasSuffix(";base64"),
              let ext = formats[String(url[..<comma].dropFirst(5).dropLast(7)).lowercased()] else {
            throw LoopError("Send a WAV, MP3, M4A, AAC, AIFF, or FLAC recording as an inline audio data URL.")
        }
        let encoded = url[url.index(after: comma)...]
        let limit = 25 * 1024 * 1024
        guard encoded.utf8.count <= ((limit + 2) / 3) * 4,
              let bytes = Data(base64Encoded: String(encoded)), !bytes.isEmpty, bytes.count <= limit else {
            throw LoopError("Send a nonempty base64 recording up to 25 MB.")
        }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension(ext)
        try bytes.write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        return try await transcribe(file, language: nil)
    }
}
