import SwiftUI

struct HuggingFaceDownloadActions: View {
    let state: LoopState

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { actions }
            VStack(alignment: .leading, spacing: 8) { actions }
        }
    }

    @ViewBuilder private var actions: some View {
        HuggingFaceBrowseLink()
        HuggingFaceDownloadButton(state: state)
    }
}

struct HuggingFaceBrowseLink: View {
    var body: some View {
        Link(destination: HuggingFaceModelLink.browseURL) {
            Label("Browse MLX models on Hugging Face", systemImage: "link")
        }
    }
}

struct HuggingFaceDownloadButton: View {
    let state: LoopState
    @State private var showingDownload = false

    var body: some View {
        Button(state.linkedDownload.map { state.downloadingID == $0.id } == true ? "View Download…" : "Download from Link…") {
            showingDownload = true
        }
        .disabled(!NativeModel.supportsMLX)
        .sheet(isPresented: $showingDownload) { HuggingFaceDownloadView(state: state) }
    }
}

private struct HuggingFaceDownloadView: View {
    let state: LoopState
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var checking: Task<Void, Never>?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Download from Hugging Face").font(.headline)
            Text("Review the model card and make sure its license permits your intended use.")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("https://huggingface.co/owner/model", text: $link)
                .accessibilityLabel("Model repository link")
                .onChange(of: link) { _, _ in
                    checking?.cancel()
                    checking = nil
                    error = nil
                }
            LabeledContent(showsHubDestination ? "Hugging Face cache" : "Models folder",
                           value: (showsHubDestination ? state.hubCacheDirectory : state.modelDirectory).path(percentEncoded: false))
                .font(.callout).foregroundStyle(.secondary)
            if !showsHubDestination, let issue = state.modelDirectoryIssue {
                Text(issue).foregroundStyle(.secondary)
            }
            if let active = state.linkedDownload, let status = state.downloads[active.id] {
                switch status {
                case .checkingCache:
                    ProgressView("Checking Hugging Face cache…")
                    Button("Cancel Download") { state.cancelDownload() }
                case .downloadingToHub:
                    ProgressView("Downloading and verifying in the Hugging Face cache…")
                    Button("Cancel Download") { state.cancelDownload() }
                case .offerModelFolder(let reason, _):
                    ModelFolderFallback(reason: reason) { state.useModelFolder(for: active) }
                case .downloading(let fraction):
                    ProgressView(active.name, value: fraction)
                    Button("Cancel Download") { state.cancelDownload() }
                case .failed(let message):
                    Text(active.name + " · " + message).font(.callout)
                }
            } else if let last = state.linkedDownload, state.isInstalled(last) {
                Label("Installed " + last.name, systemImage: "checkmark.circle")
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Download", action: download)
                    .keyboardShortcut(.defaultAction)
                    .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              checking != nil || state.downloadingID != nil)
            }
        }
        .padding(22)
        .frame(width: 480)
        .onDisappear { checking?.cancel() }
        .alert("Couldn’t start download", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private var showsHubDestination: Bool {
        if let active = state.linkedDownload {
            switch state.downloads[active.id] {
            case .downloading: return false
            case .downloadingToHub: return true
            default: break
            }
        }
        return state.saveDownloadsToHub
    }

    private func download() {
        let input = link
        guard checking == nil else { return }
        checking = Task {
            do {
                try await state.downloadFromLink(input)
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            checking = nil
        }
    }
}

struct ModelFolderFallback: View {
    let reason: String
    let useFolder: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(reason).font(.callout).foregroundStyle(.secondary)
            Button("Use Lit Loop folder for this download", action: useFolder)
        }
    }
}
