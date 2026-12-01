import SwiftUI

struct ModelTag: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .overlay { Capsule().strokeBorder(.secondary, lineWidth: 1) }
            .fixedSize()
    }
}

struct RecommendedModels: View {
    let state: LoopState
    let downloadFocus: WindowNavigation.DownloadFocus?
    let showDetails: (CatalogModel) -> Void
    @State private var availableBytes: Int64?

    @State private var category: CatalogModel.Category?
    @State private var scrollTarget: CatalogModel.ID?

    var body: some View {
        let recommended = state.recommended
        let visible = recommended.filter { model in category.map { model.categories.contains($0) } ?? true }
        let categories = CatalogModel.Category.allCases
        VStack(alignment: .leading, spacing: 10) {
            Link(destination: CatalogModel.websiteURL) {
                Label("Browse models on the website", systemImage: "arrow.up.right")
            }
            Picker("Category", selection: $category) {
                Text("All categories").tag(nil as CatalogModel.Category?)
                ForEach(categories, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
            }.pickerStyle(.menu)
            Text("Suggested third-party models. Check each model’s license before downloading from Hugging Face.")
                .font(.callout)
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if visible.isEmpty {
                        Text("No compatible MLX downloads are available for this Mac.").foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(visible) { model in
                                row(model)
                                if model.id != visible.last?.id { Divider() }
                            }
                        }
                        .scrollTargetLayout()
                        .padding(.horizontal, 12)
                        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 12))
                    }
                    HuggingFaceDownloadActions(state: state)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollPosition(id: $scrollTarget, anchor: .top)
        }
        .onChange(of: downloadFocus, initial: true) { _, focus in
            guard let focus else { return }
            category = nil
            scrollTarget = focus.modelID
        }
        .task(id: state.saveDownloadsToHub ? state.hubCacheDirectory.path : state.modelDirectory.path + (state.modelDirectoryIssue ?? "")) { refreshDiskSpace() }
        .onChange(of: state.downloadingID) { _, _ in refreshDiskSpace() }
    }

    private func row(_ model: CatalogModel) -> some View {
        let enoughSpace = availableBytes.map { $0 >= model.requiredDiskBytes } ?? true
        let status = state.downloads[model.id]
        let matching = state.models.filter { $0.catalogID == model.id }
        let installed = matching.first { state.modelAvailability[$0.id] == true } ?? matching.first
        let registered = state.isInstalled(model)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                modelInfo(model,
                          metadata: metadata(for: model), url: model.modelCardURL)
                Spacer(minLength: 6)
                ModelDetailsButton(name: model.name) { showDetails(model) }
                if registered, let record = installed {
                    let ready = state.modelAvailability[record.id] ?? record.isAvailable
                    if model.kind.supportsChat {
                        Label(ready ? "Installed" : state.unavailableLabel(for: record), systemImage: ready ? "checkmark.circle" : "externaldrive.badge.exclamationmark")
                            .foregroundStyle(.secondary)
                    } else {
                        NonCodexStartButton(state: state, model: record, available: ready)
                        if !ready {
                            Text(state.unavailableLabel(for: record)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else if state.downloadingID == model.id {
                    Button("Cancel") { state.cancelDownload() }
                } else {
                    VStack(alignment: .trailing, spacing: 6) {
                        Button(status == nil ? "Download" : "Retry") { state.install(model) }
                            .accessibilityLabel("\(status == nil ? "Download" : "Retry") \(model.name)")
                        if !model.kind.supportsChat {
                            Button("Download & Start") { state.install(model, startWhenReady: true) }
                                .accessibilityLabel("Download and start \(model.name)")
                        }
                    }
                    .disabled(state.downloadingID != nil || !state.mayInstall(model))
                }
            }
            if let status {
                switch status {
                case .checkingCache:
                    ProgressView("Checking Hugging Face cache…").controlSize(.small)
                case .downloadingToHub:
                    ProgressView("Downloading and verifying in the Hugging Face cache…").controlSize(.small)
                case .offerModelFolder(let reason, _):
                    ModelFolderFallback(reason: reason) { state.useModelFolder(for: model) }
                case .downloading(let fraction):
                    ProgressView(value: fraction)
                        .accessibilityLabel("Downloading \(model.name)")
                    Text(fraction >= 1 ? "Verifying files…" : "Downloading · \(fraction.formatted(.percent.precision(.fractionLength(0))))")
                        .font(.caption).foregroundStyle(.secondary)
                case .failed(let error):
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            } else if !state.saveDownloadsToHub && !enoughSpace && !state.isInstalled(model) {
                HStack {
                    Text("A new download needs \(model.size) plus 500 MB of free space.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Check Disk Space") { refreshDiskSpace() }.controlSize(.small)
                }
            }
        }
        .padding(.vertical, 12)
    }

    private func modelInfo(_ model: CatalogModel, metadata: String, url: URL) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.name).font(.headline)
            HStack(spacing: 6) {
                Text("Apple MLX")
                    .font(.caption.weight(.medium))
                    .fixedSize()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                if model.kind.supportsChat { ModelTag(title: "Codex picker") }
                if model.recommendedForPicker { ModelTag(title: "Recommended") }
            }
            .accessibilityElement(children: .combine)
            Text(model.purpose).foregroundStyle(.secondary)
            Text(metadata).font(.caption).foregroundStyle(.secondary)
            if let license = model.researchLicenseURL {
                ModelResearchLicenseNotice(url: license)
            }
            if model.requiresManagedVisionRuntime {
                Text("Requires 16 GB of unified memory and Python 3.11–3.14 for Apple silicon. Lit Loop installs MLX-VLM on the first request.")
                    .font(.caption).foregroundStyle(.secondary)
                Link("Llama 3.2 Community License", destination: CatalogModel.llamaVisionLicenseURL).font(.caption)
            }
            Link(destination: url) { Label(model.requiresManagedVisionRuntime ? "Model card" : "Model card and license", systemImage: "link") }
                .font(.caption)
                .accessibilityLabel("Read the \(model.name) model card on Hugging Face")
        }
    }

    private func metadata(for model: CatalogModel) -> String {
        let details = "\(model.variant) · \(model.size)"
        if model.kind.usesExternalRuntime {
            let category = model.kind == .embedding ? CatalogModel.Category.embedding : .decision
            return "\(category.rawValue) · \(details) · Requires an external runtime"
        }
        guard model.kind.supportsChat, let context = state.suggestedContext(for: model) else { return details }
        return "\(details) · Estimated fit at \(context == 8192 ? "8K" : "4K") context"
    }

    private func refreshDiskSpace() {
        availableBytes = !state.saveDownloadsToHub && state.modelDirectoryIssue == nil ? ModelDirectory.availableBytes(at: state.modelDirectory) : nil
    }
}

struct ModelResearchLicenseNotice: View {
    let url: URL

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Research or evaluation only. Commercial use requires a separate license.")
                .foregroundStyle(.secondary)
            Link("Qwen Research License", destination: url)
        }
        .font(.caption)
    }
}

struct NonCodexStartButton: View {
    let state: LoopState
    let model: LocalModel
    let available: Bool
    @State private var launching = false

    var body: some View {
        let external = model.kind.usesExternalRuntime
        let serving = !external && model.id == state.selectedID && state.phase != .stopped
        Button(serving ? "Stop Server" : "Start") {
            if serving {
                Task { await state.requestPickerChange(.stopModel) }
            } else {
                launching = true
                Task {
                    defer { launching = false }
                    await state.startInstalledModel(model)
                }
            }
        }
        .disabled(serving ? (state.phase == .stopping || state.integrating || state.connectionStage != nil)
                          : (!available || launching || (!external && (!state.canEditLaunchSettings || state.downloadingID != nil))))
        .accessibilityLabel("\(serving ? "Stop" : "Start") \(model.libraryName)")
        .help(!available ? ModelPythonExample.folderHelp :
                serving ? "Stop the transcription server." :
                external ? "Load the model in an interactive Python session in Terminal." : "Start the transcription server.")
    }
}
