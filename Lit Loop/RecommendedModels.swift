import SwiftUI

struct RecommendedModels: View {
    let state: LoopState
    let showDetails: (CatalogModel) -> Void
    @State private var availableBytes: Int64?

    @State private var category: CatalogModel.Category?

    var body: some View {
        let recommended = state.recommended
        let visible = recommended.filter { model in category.map { model.categories.contains($0) } ?? true }
        let categories = CatalogModel.Category.allCases
        VStack(alignment: .leading, spacing: 10) {
            Picker("Category", selection: $category) {
                Text("All categories").tag(nil as CatalogModel.Category?)
                ForEach(categories, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
            }.pickerStyle(.menu)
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
                        .padding(.horizontal, 12)
                        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 12))
                    }
                    HuggingFaceBrowseLink()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: state.modelDirectory.path + (state.modelDirectoryIssue ?? "")) { refreshDiskSpace() }
        .onChange(of: state.downloadingID) { _, _ in refreshDiskSpace() }
    }

    private func row(_ model: CatalogModel) -> some View {
        let enoughSpace = availableBytes.map { $0 >= model.requiredDiskBytes } ?? true
        let status = state.downloads[model.id]
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                modelInfo(model,
                          metadata: metadata(for: model), url: model.repositoryURL)
                Spacer(minLength: 6)
                ModelDetailsButton(name: model.name) { showDetails(model) }
                if let installed = state.models.first(where: { $0.catalogID == model.id }) {
                    let ready = installed.isAvailable
                    Label(ready ? "Installed" : state.unavailableLabel(for: installed), systemImage: ready ? "checkmark.circle" : "externaldrive.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                } else if state.downloadingID == model.id {
                    Button("Cancel") { state.cancelDownload() }
                } else {
                    Button(status == nil ? "Download" : "Retry") { state.install(model) }
                        .disabled(state.downloadingID != nil || !enoughSpace || !state.mayInstall(model))
                        .accessibilityLabel("\(status == nil ? "Download" : "Retry") \(model.name)")
                }
            }
            if let status {
                switch status {
                case .downloading(let fraction):
                    ProgressView(value: fraction)
                        .accessibilityLabel("Downloading \(model.name)")
                    Text(fraction >= 1 ? "Verifying files…" : "Downloading · \(fraction.formatted(.percent.precision(.fractionLength(0))))")
                        .font(.caption).foregroundStyle(.secondary)
                case .failed(let error):
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            } else if !enoughSpace && !state.isInstalled(model) {
                HStack {
                    Text("Free up \(model.size) plus 500 MB to install.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Check Disk Space") { refreshDiskSpace() }.controlSize(.small)
                }
            }
        }
        .padding(.vertical, 12)
    }

    private func modelInfo(_ model: CatalogModel, metadata: String, url: URL) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(model.name).font(.headline)
                Text("Apple MLX")
                    .font(.caption.weight(.medium))
                    .fixedSize()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
            .accessibilityElement(children: .combine)
            Text(model.purpose).foregroundStyle(.secondary)
            Text(metadata).font(.caption).foregroundStyle(.secondary)
            if model.id == "qwen25-vl-3b-mlx" {
                Link("Review Qwen’s research license before use", destination: URL(string: "https://huggingface.co/Qwen/Qwen2.5-VL-3B-Instruct/blob/main/LICENSE")!)
                    .font(.caption)
            }
            Link(destination: url) { Label("View on Hugging Face", systemImage: "link") }
                .font(.caption)
                .accessibilityLabel("View \(model.name) on Hugging Face")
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
        availableBytes = state.modelDirectoryIssue == nil ? ModelDirectory.availableBytes(at: state.modelDirectory) : nil
    }
}
