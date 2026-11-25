import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    let state: LoopState
    @Environment(\.scenePhase) private var phase
    @State private var revealableDirectory: URL?
    @State private var port: String
    @State private var copiedConnection = false

    init(state: LoopState) {
        self.state = state
        _port = State(initialValue: String(state.port))
    }

    var body: some View {
        Form {
            Section("General") {
                LoginItemControl(state: state)
                Picker("Unload when idle", selection: Binding(get: { state.idleMinutes }, set: state.setIdleMinutes)) {
                    Text("5m").tag(5)
                    Text("15m").tag(15)
                    Text("1h").tag(60)
                    Text("Off").tag(0)
                }
                .pickerStyle(.segmented)
                .help("Release MLX model memory after a period without requests.")
            }
            UpdateSettings()
            Section("Models") {
                LabeledContent("Model directory") {
                    let path = state.modelDirectory.path(percentEncoded: false)
                    Text(path).truncationMode(.middle).lineLimit(1)
                        .help(path).textSelection(.enabled).accessibilityLabel(path)
                }
                HStack {
                    Button("Choose Folder…", systemImage: "folder") { chooseModelDirectory(for: state) }
                        .disabled(state.downloadingID != nil)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([state.modelDirectory]) }
                        .disabled(revealableDirectory != state.modelDirectory || state.modelDirectoryIssue != nil)
                    if state.canRestoreDefaultModelDirectory {
                        Button("Restore Default Folder") {
                            do { try state.setModelDirectory(state.defaultModelDirectory) }
                            catch { state.notice = error.localizedDescription }
                        }
                        .disabled(state.downloadingID != nil)
                    }
                }
                if let issue = state.modelDirectoryIssue {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(state.modelDirectoryIssueTitle).font(.headline)
                            Text(issue).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Retry") { Task { await state.retryModelDirectory() } }
                    }
                }
                Text("Changing this folder applies to future downloads. Existing models stay in their current locations.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Network") {
                LabeledContent("Server port") {
                    TextField("Server port", text: $port)
                        .labelsHidden().multilineTextAlignment(.trailing).frame(width: 76)
                        .textFieldStyle(.roundedBorder).onSubmit(applyPort)
                    if port != String(state.port) {
                        Button("Apply", action: applyPort).disabled(validPort == nil)
                    }
                }
                .disabled(!state.canEditLaunchSettings)
                if validPort == nil { Text("Enter a port from 1024 to 65535.").font(.callout) }
                Picker("Allow network access", selection: Binding(get: { state.networkMode }, set: state.setNetworkMode)) {
                    Text("This Mac only").tag(InferenceNetworkMode.local)
                    Text(state.tailscaleAvailable ? "Tailscale" : "Tailscale (unavailable)")
                        .tag(InferenceNetworkMode.tailscale).disabled(!state.tailscaleAvailable)
                    Text("This network").tag(InferenceNetworkMode.lan)
                }
                .pickerStyle(.radioGroup)
                .disabled(!state.canEditLaunchSettings)
                Text(networkDescription).font(.callout).foregroundStyle(.secondary)
                if !state.canEditLaunchSettings {
                    Text("Stop the model to change network settings.").font(.callout).foregroundStyle(.secondary)
                }
                if state.clientConnectionText != nil {
                    Button(copiedConnection ? "Copied" : "Copy Endpoint and Access Token") {
                        guard let details = state.clientConnectionText else { return }
                        NSPasteboard.general.clearContents()
                        copiedConnection = NSPasteboard.general.setString(details, forType: .string)
                    }
                    .help("Copies the model endpoint and its bearer token to the clipboard")
                }
            }
        }
        .formStyle(.grouped)
        .task(id: DirectoryCheck(folder: state.modelDirectory, issue: state.modelDirectoryIssue, phase: phase)) {
            let folder = state.modelDirectory
            let exists = await Task.detached(priority: .utility) {
                FileManager.default.fileExists(atPath: folder.path)
            }.value
            if !Task.isCancelled { revealableDirectory = exists ? folder : nil }
        }
        .onChange(of: state.port) { _, new in port = String(new) }
        .onChange(of: state.clientConnectionText) { _, _ in copiedConnection = false }
    }

    private var validPort: Int? {
        guard let n = Int(port), (1024...65535).contains(n) else { return nil }
        return n
    }

    private func applyPort() {
        if let validPort { state.savePort(validPort) }
    }

    private var networkDescription: String {
        switch state.networkMode {
        case .local: "Only this Mac can reach the model server."
        case .tailscale: "Devices on your tailnet can reach the model server using its access token."
        case .lan: "LAN clients send prompts and the access token over unencrypted HTTP. Use only on a trusted network."
        }
    }

    private struct DirectoryCheck: Equatable {
        let folder: URL
        let issue: String?
        let phase: ScenePhase
    }
}

@MainActor @Observable
final class LoginItemSetting {
    private(set) var status: SMAppService.Status?
    private(set) var pending: Bool?
    private var refreshing = false
    private var revision = 0
    private let readStatus: @Sendable () -> SMAppService.Status

    init(readStatus: @escaping @Sendable () -> SMAppService.Status = { SMAppService.mainApp.status }) {
        self.readStatus = readStatus
    }

    func refresh() async {
        guard !refreshing, pending == nil else { return }
        refreshing = true
        defer { refreshing = false }
        let ticket = revision
        let result = await Task.detached(operation: readStatus).value
        if ticket == revision { status = result }
    }

    func change(to enabled: Bool) async throws {
        guard pending == nil else { return }
        pending = enabled
        revision += 1
        defer { pending = nil }
        let result = await Task.detached {
            if enabled { try SMAppService.mainApp.register() }
            else { try await SMAppService.mainApp.unregister() }
        }.result
        status = await Task.detached(operation: readStatus).value
        try result.get()
    }
}

private struct LoginItemControl: View {
    let state: LoopState
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let setting = state.loginItem
        HStack {
            Toggle(isOn: Binding(
                get: { setting.pending ?? (setting.status == .enabled || setting.status == .requiresApproval) },
                set: { enabled in
                    Task {
                        do { try await setting.change(to: enabled) }
                        catch { state.notice = "Couldn’t change the login item. " + error.localizedDescription }
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Launch at login")
                    Text("Starts in the menu bar when you log in.").font(.callout).foregroundStyle(.secondary)
                }
            }
            .disabled(setting.status == nil || setting.pending != nil)
            if setting.status == nil || setting.pending != nil {
                ProgressView().controlSize(.small).accessibilityLabel("Checking login item")
            }
        }
        .task(id: phase) {
            if phase == .active || setting.status == nil { await setting.refresh() }
        }
        if setting.status == .requiresApproval {
            Button("Allow in Login Items Settings…") { SMAppService.openSystemSettingsLoginItems() }
        }
    }
}

@MainActor
func chooseModelDirectory(for state: LoopState) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.directoryURL = state.modelDirectory
    panel.prompt = "Use Folder"
    guard panel.runModal() == .OK, let folder = panel.url else { return }
    do {
        try state.setModelDirectory(folder)
    } catch {
        state.notice = error.localizedDescription
    }
}
