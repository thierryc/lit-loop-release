import Foundation
import FoundationModels
import Speech
#if LIT_LOOP_PCC_TEST
import Security
#endif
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
    var workerIsUsable: (() -> Bool)? = nil
    nonisolated static let onDeviceAlias = "lit-loop-apple"
    nonisolated static let privateCloudComputeAlias = "lit-loop-apple-pcc"

    nonisolated static var hasPrivateCloudComputeEntitlement: Bool {
        #if LIT_LOOP_PCC_TEST
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.private-cloud-compute" as CFString, nil),
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return (value as? Bool) == true
        #else
        return false
        #endif
    }

    static var privateCloudComputeAvailable: Bool {
        #if LIT_LOOP_PCC_TEST
        guard #available(macOS 27, *), hasPrivateCloudComputeEntitlement else { return false }
        return PrivateCloudComputeLanguageModel().isAvailable
        #else
        return false
        #endif
    }

    // Apple documents a 32K context for this model. The service enforces the actual limit.
    nonisolated static let privateCloudComputeContext = 32_768

    @available(macOS 26, *)
    static func system(allowPrivateCloudCompute: Bool = false) throws -> Self {
        if let reason = systemUnavailable { throw LoopError(reason) }
        let local = SystemLanguageModel.default
        let session = LanguageModelSession(model: local)
        #if LIT_LOOP_PCC_TEST
        var overflowSession: NativeResponses.SessionFactory?
        var respond: (String) async throws -> String = { try await session.respond(to: $0).content }
        if allowPrivateCloudCompute {
            guard #available(macOS 27, *), hasPrivateCloudComputeEntitlement else {
                throw LoopError("Private Cloud Compute requires an eligible, Apple-entitled build of Lit Loop.")
            }
            let cloud = PrivateCloudComputeLanguageModel()
            overflowSession = { tools, transcript in
                guard cloud.isAvailable else { throw LoopError("Private Cloud Compute is currently unavailable.") }
                return LanguageModelSession(model: cloud, tools: tools, transcript: transcript)
            }
            respond = { prompt in
                if try await local.tokenCount(for: prompt) < local.contextSize {
                    return try await session.respond(to: prompt).content
                }
                guard cloud.isAvailable else { throw LoopError("Private Cloud Compute is currently unavailable.") }
                return try await LanguageModelSession(model: cloud).respond(to: prompt).content
            }
        }
        let cloudFallback = overflowSession
        #else
        guard !allowPrivateCloudCompute else {
            throw LoopError("Private Cloud Compute requires an eligible, Apple-entitled build of Lit Loop.")
        }
        let respond: (String) async throws -> String = { try await session.respond(to: $0).content }
        let cloudFallback: NativeResponses.SessionFactory? = nil
        #endif
        let vision = systemSupportsImages
        let speech = systemSupportsSpeech
        var transcribe: (@MainActor @Sendable (URL, String?) async throws -> String)?
        if speech {
            transcribe = { file, language in try await AppleSpeech.transcribe(file, language: language) }
        }
        let context = allowPrivateCloudCompute ? privateCloudComputeContext : local.contextSize
        return Self(supportsImages: vision, transcribe: transcribe, context: context, respond: respond, events: { data in
            NativeResponses.events(data, supportsImages: vision, supportsAudio: speech, systemBudget: local,
                                   overflowSession: cloudFallback) { LanguageModelSession(model: local, tools: $0, transcript: $1) }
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

    static func load(folder: URL, visionRuntimeDirectory: URL = LoopPaths.visionRuntime) async throws -> Self {
        #if arch(arm64)
        if #available(macOS 27, *) {
            let configurationData = try Data(contentsOf: folder.appending(path: "config.json"))
            let config = try JSONSerialization.jsonObject(with: configurationData) as? [String: Any] ?? [:]
            let kind = try MLXModelKind.detect(folder: folder, configurationData: configurationData)
            guard kind != .audio else { throw LoopError("Start this model for audio transcription.") }
            guard kind.supportsChat else { throw LoopError("Use this model folder with its dedicated MLX runtime.") }
            let vision = kind == .vision
            let textConfig = config["text_config"] as? [String: Any]
            let context = mlxContextLimit(declared: config["max_position_embeddings"] as? Int ?? textConfig?["max_position_embeddings"] as? Int)
            if config["model_type"] as? String == "mllama" {
                let worker = try ManagedVisionWorker(folder: folder, runtimeDirectory: visionRuntimeDirectory, context: context)
                do { try await worker.waitUntilReady() }
                catch { await worker.stop(); throw error }
                return Self(supportsImages: true, context: context, respond: { prompt in
                    let data = try JSONSerialization.data(withJSONObject: ["input": prompt])
                    var answer = ""
                    for try await event in worker.events(data) {
                        if case .text(let delta) = event { answer += delta }
                    }
                    return answer
                }, events: { worker.events($0) }, release: { await worker.stop() }, workerIsUsable: { worker.isUsable })
            }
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
