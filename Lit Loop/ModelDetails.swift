import FoundationModels
import SwiftUI

struct AppleIntelligenceUsageNotice: View {
    var body: some View {
        Text("Apple’s [Apple Intelligence Usage Terms](https://support.apple.com/en-us/148587) apply when you use this model through Lit Loop.")
    }
}

struct ModelDetailsButton: View {
    let name: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: "info.circle") }
            .buttonStyle(.borderless)
            .accessibilityLabel("Model details for \(name)")
            .help("Model details for \(name)")
    }
}

struct ModelDetails: View {
    let local: LocalModel?
    let catalog: CatalogModel?
    let available: Bool
    @State private var example: ModelPythonExample?
    @Environment(\.dismiss) private var dismiss
    @State private var metadata: ModelFileMetadata?
    private var builtIn: Bool { local == nil && catalog == nil }
    private var kind: MLXModelKind { local?.kind ?? catalog?.kind ?? .text }

    private var inputDescription: String {
        if builtIn {
            var inputs = ["Text"]
            if NativeModel.systemSupportsImages { inputs.append("images") }
            if NativeModel.systemSupportsSpeech { inputs.append("spoken audio") }
            return inputs.formatted(.list(type: .and))
        }
        switch kind {
        case .audio: return "Audio"
        case .vision: return "Text and images"
        case .text: return "Text"
        case .embedding: return "Text, images, audio and video"
        case .decision: return "Text, images or video with a decision schema"
        }
    }

    private var outputDescription: String {
        switch kind {
        case .audio: "Transcription"
        case .embedding: "Embedding vectors"
        case .decision: "Option probabilities"
        case .vision, .text: "Text"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text(local?.libraryName ?? catalog?.name ?? "Apple Intelligence")
                    .font(.title2.bold()).textSelection(.enabled)
                if let purpose = catalog?.purpose { Text(purpose).foregroundStyle(.secondary) }
            }
            .padding(20)
            Divider()
            Form {
                Section("Model") {
                    if catalog?.requiresManagedVisionRuntime == true || metadata?.architecture == "mllama" {
                        LabeledContent("Runtime", value: "MLX-VLM managed by Lit Loop")
                    } else {
                        LabeledContent("Runtime", value: builtIn ? "Apple Foundation Models" : kind.usesExternalRuntime ? "External MLX runtime" : "Apple MLX")
                    }
                    LabeledContent("Input", value: inputDescription)
                    LabeledContent("Output", value: outputDescription)
                    if let architecture = metadata?.architecture { LabeledContent("Architecture", value: architecture) }
                    if let bits = metadata?.bits { LabeledContent("Quantization", value: "\(bits)-bit") }
                    else if let catalog { LabeledContent(catalog.variant.hasSuffix("-bit") ? "Quantization" : "Variant", value: catalog.variant) }
                }
                if builtIn {
                    if #available(macOS 26, *), NativeModel.systemUnavailable == nil {
                        LabeledContent("Context window", value: "\(SystemLanguageModel.default.contextSize.formatted()) tokens")
                    }
                    Text("Instructions, chat history, tools, and the reply share one context window. If a request is too large, start a shorter chat or enable fewer tools.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    AppleIntelligenceUsageNotice().font(.callout)
                    Link("Foundation Models acceptable use requirements", destination: URL(string: "https://developer.apple.com/support/terms/acceptable-use-requirements-for-the-foundation-models-framework/")!)
                    LabeledContent("Storage", value: "Managed by macOS")
                } else {
                    if kind.supportsChat, catalog != nil || metadata != nil {
                        Section("Context and memory") {
                            if let context = metadata?.context {
                                LabeledContent("Model context limit", value: "\(context.formatted()) tokens")
                            }
                            if let metadata {
                                LabeledContent("Codex context limit", value: "\(NativeModel.mlxContextLimit(declared: metadata.context).formatted()) tokens")
                            }
                            if let estimate = catalog?.estimatedAt4K {
                                LabeledContent("Estimated memory at 4K tokens", value: "\(estimate) GiB")
                            }
                            if let estimate = catalog?.estimatedAt8K {
                                LabeledContent("Estimated memory at 8K tokens", value: "\(estimate) GiB")
                            }
                        }
                    }
                    Section("Files") {
                        if let catalog {
                            LabeledContent("Download size", value: catalog.size)
                            LabeledContent("Model card and license") {
                                Link(catalog.repository, destination: catalog.repositoryURL
                                    .appending(path: "blob").appending(path: catalog.revision).appending(path: "README.md"))
                            }
                            if let license = catalog.researchLicenseURL {
                                ModelResearchLicenseNotice(url: license)
                            }
                            if catalog.requiresManagedVisionRuntime {
                                Link("Llama 3.2 Community License", destination: CatalogModel.llamaVisionLicenseURL)
                            }
                        }
                        if let bytes = metadata?.weightBytes {
                            LabeledContent("Weight files", value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        }
                        if let local {
                            LabeledContent("Model folder") {
                                Text(local.file.path(percentEncoded: false))
                                    .multilineTextAlignment(.trailing).textSelection(.enabled)
                            }
                            if let sample = ModelPythonExample(local) {
                                PythonExampleAction(available: available) { example = sample }
                                if !available { Text(ModelPythonExample.folderHelp).font(.callout).foregroundStyle(.secondary) }
                            }
                            if available {
                                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([local.file]) }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
                .padding(14)
        }
        .frame(width: 480, height: builtIn ? 440 : 510)
        .sheet(item: $example) { original in
            PythonExampleSheet(example: local.flatMap(ModelPythonExample.init) ?? original, available: available)
        }
        .task(id: local?.file) {
            guard let local else { return }
            let result = await Task.detached(priority: .utility) {
                local.isAvailable ? ModelFileMetadata.read(local.file) : nil
            }.value
            if !Task.isCancelled { metadata = result }
        }
    }
}

struct ModelFileMetadata: Sendable {
    let architecture: String?
    let bits: Int?
    let context: Int?
    let weightBytes: Int64?

    static func read(_ folder: URL) -> Self {
        var config: [String: Any] = [:]
        if let handle = try? FileHandle(forReadingFrom: folder.appending(path: "config.json")) {
            defer { try? handle.close() }
            if let data = try? handle.read(upToCount: 2 * 1024 * 1024),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                config = object
            }
        }
        let text = config["text_config"] as? [String: Any]
        let quantization = (config["quantization"] ?? config["quantization_config"]) as? [String: Any]
        let context = config["max_position_embeddings"] as? Int ?? text?["max_position_embeddings"] as? Int
        let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let weights = files?.filter { $0.pathExtension == "safetensors" } ?? []
        let sizes = weights.compactMap { url -> Int64? in
            let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true, let size = values?.fileSize else { return nil }
            return Int64(size)
        }
        return Self(architecture: config["model_type"] as? String, bits: quantization?["bits"] as? Int,
                    context: context, weightBytes: !sizes.isEmpty && sizes.count == weights.count ? sizes.reduce(0, +) : nil)
    }
}
