import Foundation
import FoundationModels
import Speech
#if arch(arm64)
import MLXFoundationModels
import MLXHuggingFace
import MLXVLM
import MLXLLM
import MLXLMCommon
import Tokenizers
#endif

@MainActor
struct NativeModel {
    var supportsImages = false
    var transcribe: (@MainActor @Sendable (URL, String?) async throws -> String)? = nil
    let context: Int
    let respond: (String) async throws -> String
    let events: @MainActor @Sendable (Data) -> AsyncThrowingStream<NativeEvent, Error>
    let release: () async -> Void
    @available(macOS 26, *)
    static func system() throws -> Self {
        if let reason = systemUnavailable { throw LoopError(reason) }
        let session = LanguageModelSession()
        let vision = systemSupportsImages
        let speech = systemSupportsSpeech
        var transcribe: (@MainActor @Sendable (URL, String?) async throws -> String)?
        if speech {
            transcribe = { file, language in try await AppleSpeech.transcribe(file, language: language) }
        }
        return Self(supportsImages: vision, transcribe: transcribe, context: SystemLanguageModel.default.contextSize, respond: { try await session.respond(to: $0).content }, events: { data in
            NativeResponses.events(data, supportsImages: vision, supportsAudio: speech, systemBudget: .default) { LanguageModelSession(tools: $0, transcript: $1) }
        }, release: {})
    }

    static var systemSupportsImages: Bool {
        if #available(macOS 27, *) { return SystemLanguageModel.default.capabilities.contains(.vision) }
        return false
    }

    static var systemSupportsSpeech: Bool {
        if #available(macOS 26, *) { return SpeechTranscriber.isAvailable }
        return false
    }

    static var systemUnavailable: String? {
        guard #available(macOS 26, *) else { return "Apple Intelligence requires macOS 26 or later." }
        switch SystemLanguageModel.default.availability {
        case .available: return nil
        case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in System Settings to use the built-in model."
        case .unavailable(.modelNotReady): return "macOS is preparing the Apple Intelligence model. Try again after the download finishes."
        default: return "Apple Intelligence is unavailable on this Mac."
        }
    }

    static var supportsMLX: Bool {
        #if arch(arm64)
        if #available(macOS 27, *) { return true }
        #endif
        return false
    }

    nonisolated static func mlxContextLimit(declared: Int?) -> Int {
        min(8192, declared ?? 4096)
    }

    static func load(folder: URL) async throws -> Self {
        #if arch(arm64)
        if #available(macOS 27, *) {
            let configurationData = try Data(contentsOf: folder.appending(path: "config.json"))
            let config = try JSONSerialization.jsonObject(with: configurationData) as? [String: Any] ?? [:]
            let kind = try MLXModelKind.detect(folder: folder, configurationData: configurationData)
            guard kind != .audio else { throw LoopError("Start this model for audio transcription.") }
            guard kind.supportsChat else { throw LoopError("Use this model folder with its dedicated MLX runtime.") }
            let vision = kind == .vision
            let model = MLXLanguageModel(configuration: .init(directory: folder),
                                         capabilities: vision ? [.vision, .toolCalling] : [.toolCalling], weightsLocation: { _ in folder },
                                         progress: .init()) { _, progress in
                if vision {
                    return try await VLMModelFactory.shared.loadContainer(
                        from: folder, using: #huggingFaceTokenizerLoader(), progress: progress)
                }
                return try await LLMModelFactory.shared.loadContainer(
                    from: folder, using: #huggingFaceTokenizerLoader(), progress: progress)
            }
            do {
                try await model.preload()
                try Task.checkCancellation()
                let session = LanguageModelSession(model: model)
                let textConfig = config["text_config"] as? [String: Any]
                let context = mlxContextLimit(declared: config["max_position_embeddings"] as? Int ?? textConfig?["max_position_embeddings"] as? Int)
                return Self(supportsImages: vision, context: context, respond: { try await session.respond(to: $0).content },
                            events: { data in NativeResponses.events(data, supportsImages: vision) { LanguageModelSession(model: model, tools: $0, transcript: $1) } },
                            release: { await model.evict() })
            } catch {
                await model.evict()
                throw error
            }
        }
        #endif
        throw LoopError("MLX models require Apple silicon and macOS 27 or later.")
    }
}
