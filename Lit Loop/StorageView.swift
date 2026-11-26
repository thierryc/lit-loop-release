import Darwin
import SwiftUI

enum ModelStorage {
    static func size(_ url: URL) -> Int64 {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        if values.isDirectory != true { return Int64(values.fileSize ?? 0) }
        guard let files = fm.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var bytes: Int64 = 0
        var counted = Set<URL>()
        for case let file as URL in files {
            // Hugging Face snapshots commonly link to shared blob files.
            let target = file.resolvingSymlinksInPath()
            guard counted.insert(target).inserted,
                  let values = try? target.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            bytes += Int64(values.fileSize ?? 0)
        }
        return bytes
    }

    static func interrupted(in root: URL = ModelDownloads.root, requireMarker: Bool = false) -> [URL] {
        guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { return [] }
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        return items.filter {
            let name = $0.lastPathComponent
            let values = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let prefix = ".download-"
            guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                  values?.isDirectory == true, values?.isSymbolicLink == false,
                  !requireMarker || FileManager.default.fileExists(atPath: $0.appending(path: ".lit-local-loop-download").path),
                  let lease = ModelDownloads.lockStaging($0) else { return false }
            close(lease)
            return true
        }
    }
}

struct StorageView: View {
    let state: LoopState
    @Environment(\.dismiss) private var dismiss
    @State private var copiedPreset: UUID?
    @State private var pending: LocalModel?
    @State private var abandoned: [URL] = []
    @State private var sizes: [URL: Int64] = [:]
    @State private var clean = false
    @State private var revision = 0
    private var idle: Bool { state.downloadingID == nil }

    var body: some View {
        VStack(alignment: .leading) {
            Text("Manage Storage").font(.title2.bold())
            List {
                if #available(macOS 26, *) { LabeledContent("Apple Intelligence", value: "Managed by macOS") }
                ForEach(state.models) { model in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(model.libraryName).font(.headline)
                            if model.recommendedForPicker { ModelTag(title: "Recommended") }
                            Spacer()
                            if let bytes = sizes[model.file] { Text(bytes.formatted(.byteCount(style: .file))) }
                        }
                        Text(model.file.path(percentEncoded: false)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        HStack {
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(model.filesToReveal) }
                            if let preset = model.llamaPreset {
                                Button(copiedPreset == model.id ? "Copied" : "Copy Llama Preset") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(preset, forType: .string)
                                    copiedPreset = model.id
                                }
                            }
                            Button(!model.isManaged ? "Remove from Library" : "Move to Trash…") {
                                if !model.isManaged { state.remove(model) } else { pending = model }
                            }.disabled(!idle || (model.id == state.selectedID && !state.canEditLaunchSettings))
                        }.controlSize(.small)
                        if !model.isMLX {
                            Text("To use this GGUF in Llama App, add the copied preset to ~/.config/llama/models.user.ini and reopen Llama App.")
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            CompanionButton(app: .llama).controlSize(.small)
                        }
                    }.padding(.vertical, 4)
                }
                if idle && !abandoned.isEmpty {
                    LabeledContent("Interrupted downloads", value: abandoned.reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) }.formatted(.byteCount(style: .file)))
                    Button("Clean Up Interrupted Downloads…") { clean = true }
                }
            }
            if let notice = state.notice { Text(notice).foregroundStyle(.secondary) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding().frame(minWidth: 540, minHeight: 300)
        .task(id: "\(state.models.map(\.id)) / \(idle) / \(revision) / \(state.modelDirectory.path) / \(state.modelDirectoryIssue ?? "")") {
            let models = state.models, roots = state.managedModelRoots, defaultRoot = state.defaultModelDirectory, includePartial = idle
            let (stale, measured) = await Task.detached(priority: .utility) {
                let stale = includePartial ? Set(roots).flatMap { ModelStorage.interrupted(in: $0, requireMarker: $0 != defaultRoot) } : []
                var measured: [URL: Int64] = [:]
                for model in models { measured[model.file] = model.filesToReveal.reduce(0) { $0 + ModelStorage.size($1) } }
                for url in stale { measured[url] = ModelStorage.size(url) }
                return (stale, measured)
            }.value
            if !Task.isCancelled { abandoned = stale; sizes = measured }
        }
        .confirmationDialog("Move this model to Trash?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { model in
            Button("Move to Trash", role: .destructive) { if idle { state.remove(model) } }
        } message: { model in Text("\(model.libraryName) · \((sizes[model.file] ?? 0).formatted(.byteCount(style: .file)))") }
        .confirmationDialog("Move interrupted downloads to Trash?", isPresented: $clean) {
            Button("Move to Trash", role: .destructive) {
                guard idle else { return }
                do {
                    let current = Set(state.managedModelRoots.flatMap { ModelStorage.interrupted(in: $0, requireMarker: $0 != state.defaultModelDirectory) })
                    for url in abandoned where current.contains(url) {
                        guard let lease = ModelDownloads.lockStaging(url) else { continue }
                        defer { close(lease) }
                        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    }
                } catch { state.notice = error.localizedDescription }
                revision += 1
            }
        }
    }
}
