import AVFoundation
import Foundation
import MLXAudioCore
import MLXAudioSTT

// The worker stays resident until its owning runtime unloads it. Only the app supplies paths.
@main
enum Transcriber {
    struct Request: Decodable { let file: URL; let language: String? }

    static func reply(_ fields: [String: String]) throws {
        var bytes = Data("LIT ".utf8)
        bytes.append(try JSONEncoder().encode(fields))
        bytes.append(10)
        try FileHandle.standardOutput.write(contentsOf: bytes)
    }

    static func main() async {
        do {
            guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileReadInvalidFileName) }
            let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            // The upstream loader falls back to the Hub when this local asset is missing.
            guard FileManager.default.isReadableFile(atPath: folder.appendingPathComponent("tokenizer.json").path) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            let model = try await WhisperModel.fromDirectory(folder)
            try reply(["status": "ready"])
            while let line = readLine() {
                do {
                    let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
                    let input = try AVAudioFile(forReading: request.file)
                    guard input.length > 0, Double(input.length) / input.processingFormat.sampleRate <= 3600 else {
                        throw NSError(domain: "LitTranscriber", code: 1, userInfo: [NSLocalizedDescriptionKey: "Choose an audio recording up to one hour long."])
                    }
                    let (_, samples) = try loadAudioArray(from: request.file, sampleRate: 16_000)
                    let parameters = STTGenerateParameters(maxTokens: model.defaultGenerationParameters.maxTokens, temperature: 0, language: request.language ?? Locale.current.language.languageCode?.identifier ?? "en")
                    let result = model.generate(audio: samples, generationParameters: parameters)
                    try reply(["text": result.text])
                } catch { try reply(["error": error.localizedDescription]) }
            }
        } catch {
            try? reply(["error": error.localizedDescription])
            exit(1)
        }
    }
}
