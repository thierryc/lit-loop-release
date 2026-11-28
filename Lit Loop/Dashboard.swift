import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct Dashboard: View {
    let state: LoopState
    let navigation: WindowNavigation
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var navigation = navigation
        NavigationSplitView {
            List(AppSection.allCases, selection: Binding<AppSection?>(
                get: { navigation.section }, set: { if let next = $0 { navigation.section = next } }
            )) { destination in
                Label(destination.rawValue, systemImage: destination.icon)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .tag(destination)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 145, ideal: 170, max: 220)
        } detail: {
            Group {
                switch navigation.section {
                case .apps: AppsView(state: state, showHelp: navigation.showConnectionHelp)
                case .models: ModelsView(state: state, navigation: navigation)
                case .settings: SettingsView(state: state)
                case .help: CodexHelpView(showRecovery: navigation.showConnectionHelp)
                }
            }
            .navigationTitle(navigation.section.rawValue)
            .frame(minWidth: 485, maxWidth: .infinity, maxHeight: .infinity)
        }
        .quickLookPreview($navigation.recoveryGuide)
        .frame(minWidth: 680, minHeight: 430)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                state.systemUnavailable = NativeModel.systemUnavailable
                Task { await state.refreshModelLibrary() }
            }
        }
        .alert("Lit Loop", isPresented: Binding(
            get: { state.notice != nil }, set: { if !$0 { state.notice = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(state.notice ?? "") }
    }
}

private struct CodexHelpView: View {
    let showRecovery: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                AppGroup("Start a local Codex chat") {
                    Text("1. In Lit Loop, open **Apps** and choose **Connect** next to ChatGPT. Follow the restart prompt if it appears.")
                    Text("2. In the ChatGPT desktop app, select **Codex** and stay in that mode. Open your project or add its local folder, then start a **new chat** in that project. This gives the chat access to the project files.")
                    Text("3. Before sending your first message, choose an available local model from the Codex model picker. Keep Lit Loop open and start with a short, focused task.")
                }
                AppGroup("Switching models during a chat") {
                    Text("Codex can carry earlier messages and tool results into the next turn. When a long chat is compacted, Codex can carry part of that history forward in an encrypted summary that Lit Loop’s local models can’t read.")
                    Text("To use a local model, start a new Codex chat in the same project and paste a short, plain-text handoff with the goal, key decisions, relevant files, and next step. To continue the original chat, switch back to the model that compacted it.")
                }
                AppGroup("Experimental limits") {
                    Text("Many local models have much smaller context windows than large cloud models such as GPT or Claude. Instructions, file excerpts, chat history, tools, and the reply all share that space. Even a fresh chat can run out of room with large inputs or many tools enabled.")
                    Text("Work on one small task at a time and include only the files and tools it needs. Tool support varies by model.")
                }
                Button("Connection and recovery help", systemImage: "questionmark.circle", action: showRecovery)
                    .buttonStyle(.link)
            }
            .textSelection(.enabled)
            .padding(20)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
    }
}

private struct AppsView: View {
    let state: LoopState
    let showHelp: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var diagnostics = false
    @State private var chatGPTInstalled: Bool?
    @State private var runningCompanions = Set<CompanionApp>()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                AppGroup("Integrations") {
                    VStack(alignment: .leading, spacing: 10) {
                        IntegrationRow(title: CodexIntegration.displayName,
                                       detail: CodexIntegration.integrationDescription) {
                            Image(.chatIntegrationLogo)
                                .resizable().scaledToFit()
                                .frame(width: 64, height: 64)
                        } action: {
                            Button(state.linked ? "Disconnect" : "Connect") { Task { await state.requestPickerChange(.connection(!state.linked)) } }
                                .disabled(!state.canChangeConnection || (!state.linked && (!state.hasChatModels || chatGPTInstalled != true)))
                        }
                        Button("Connection help", systemImage: "questionmark.circle", action: showHelp)
                            .buttonStyle(.link)
                        if chatGPTInstalled == nil {
                            ProgressView("Checking ChatGPT…").controlSize(.small)
                        } else if chatGPTInstalled == false {
                            Text("Install ChatGPT for Mac to connect Codex.").foregroundStyle(.secondary)
                        } else if !state.hasChatModels && state.mlxModels.contains(where: { $0.kind.supportsChat && state.modelAvailability[$0.id] == nil }) {
                            ProgressView("Checking local models…").controlSize(.small)
                        } else if !state.hasChatModels {
                            Text("Enable Apple Intelligence or install a text or vision model to use in Codex.").foregroundStyle(.secondary)
                        }
                        if let activity = state.connectionActivity {
                            HStack { ProgressView().controlSize(.small); Text(activity) }
                        } else if state.linked {
                            if state.sharedPicker {
                                Label("Connected to the Codex model picker", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                            } else {
                                Picker("New Codex chats", selection: Binding(get: { state.newChatProvider }, set: { id in
                                    guard let id else { return }
                                    Task { await state.requestPickerChange(.defaultProvider(local: id == CodexIntegration.provider)) }
                                })) {
                                    if state.newChatProvider != "openai" && state.newChatProvider != CodexIntegration.provider {
                                        Text(state.newChatProvider ?? "Choose a provider").tag(state.newChatProvider)
                                    }
                                    Text("GPT (OpenAI)").tag(Optional("openai"))
                                    Text("Lit Loop").tag(Optional(CodexIntegration.provider))
                                }
                            }
                        }
                    }
                    .padding(16)
                    .appCardSurface()
                    ClaudeCodeCard(state: state)
                }
                AppGroup("Companion apps") {
                    VStack(alignment: .leading, spacing: 10) {
                        LabeledContent("llama.cpp (GGUF)") { CompanionButton(app: .llama) }
                        if runningCompanions.contains(.llama) {
                            Toggle("Include llama.cpp models in Codex", isOn: Binding(
                                get: { state.llamaSwitchIsOn },
                                set: { enabled in Task { await state.requestPickerChange(.llama(enabled)) } }
                            ))
                            .toggleStyle(.switch)
                            .disabled(!state.managesCompanionModels || !state.canChangeConnection)
                        } else {
                            Text("Run Llama App to show its Codex switch.").font(.callout).foregroundStyle(.secondary)
                        }
                        Divider()
                        LabeledContent { CompanionButton(app: .ollama) } label: { Label("Ollama models", systemImage: "server.rack") }
                        if runningCompanions.contains(.ollama) {
                            Toggle("Include Ollama models in Codex", isOn: Binding(
                                get: { state.ollamaSwitchIsOn },
                                set: { enabled in Task { await state.requestPickerChange(.ollama(enabled)) } }
                            ))
                            .toggleStyle(.switch)
                            .disabled(!state.managesCompanionModels || !state.ollamaDetected || !state.canChangeConnection)
                            if state.managesCompanionModels && !state.ollamaDetected {
                                Text("Choose models in Ollama’s ChatGPT settings first.").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        if let message = state.ollamaMessage {
                            Text(message).font(.callout).foregroundStyle(.secondary)
                        }
                        if !runningCompanions.isEmpty && !state.managesCompanionModels {
                            Text("Connect the shared Codex picker to manage companion models.").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .padding(16)
                    .appCardSurface()
                }
                if state.canDiagnoseSelection {
                    Button("Model Diagnostics…") { diagnostics = true }
                }
                HuggingFaceDownloadActions(state: state)
            }
            .padding(20)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .task(id: scenePhase) {
            guard scenePhase == .active || chatGPTInstalled == nil else { return }
            let installed = await Task.detached {
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: CodexIntegration.bundleIdentifier) != nil
            }.value
            guard !Task.isCancelled else { return }
            chatGPTInstalled = installed
        }
        .onReceive(NSWorkspace.shared.publisher(for: \.runningApplications)) { apps in
            runningCompanions = Set(CompanionApp.allCases.filter { $0.isRunning(in: apps) })
        }
        .task(id: state.linked && scenePhase == .active && state.connectionStage == nil) {
            if state.linked && scenePhase == .active && state.connectionStage == nil { await state.refreshNewChatProvider() }
        }
        .onDisappear { state.dismissOllamaMessage() }
        .sheet(isPresented: $diagnostics) { ModelDiagnostics(state: state) }
    }
}

private struct ClaudeCodeCard: View {
    let state: LoopState
    @Environment(\.scenePhase) private var scenePhase
    @State private var executable: URL?
    @State private var checked = false
    @State private var opening = false
    @State private var choosingModel = false
    @State private var appIcon: NSImage?

    var body: some View {
        IntegrationRow(title: "Claude Code", detail: "Use Apple Intelligence and local MLX chat models in Claude Code.") {
            if let appIcon {
                Image(nsImage: appIcon).resizable().scaledToFit()
            } else {
                Image(systemName: "terminal").font(.title)
            }
        } action: {
            if checked && executable == nil {
                Link("Get Claude Code", destination: URL(string: "https://code.claude.com/docs/en/setup")!)
            } else {
                HStack {
                    Button(state.claudeConnection == nil ? "Connect" : "New Session…") { choosingModel = true }
                        .help("Choose a local model, tools, and project folder for Claude Code.")
                        .disabled(executable == nil || state.claudeModels.isEmpty || !state.canChangeConnection || opening)
                    if state.claudeConnection != nil {
                        Button("Disconnect") { Task { await state.disconnectClaude() } }
                            .disabled(opening || !state.canChangeConnection)
                    }
                }
            }
        }
        .padding(16)
        .appCardSurface()
        .sheet(isPresented: $choosingModel) {
            ClaudeCodeSetup(models: state.claudeModels) { alias, allTools in
                choosingModel = false
                Task { await launch(alias, allTools: allTools) }
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active || !checked else { return }
            let (cli, claude) = await Task.detached {
                let home = FileManager.default.homeDirectoryForCurrentUser
                let paths = [home.appending(path: ".local/bin/claude").path, "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
                let shellPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
                    .filter { $0.hasPrefix("/") }.map { String($0) + "/claude" }
                return (LoopPaths.executable(in: paths + shellPaths), NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop"))
            }.value
            guard !Task.isCancelled else { return }
            executable = cli
            appIcon = claude.map { NSWorkspace.shared.icon(forFile: $0.path) }
            checked = true
        }
    }

    private func launch(_ alias: String, allTools: Bool) async {
        guard let executable, !opening else { return }
        opening = true
        defer { opening = false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Start Session"
        panel.message = "Choose the project folder for Claude Code."
        guard await panel.begin() == .OK, let folder = panel.url else { return }
        let alreadyConnected = state.claudeConnection != nil
        do {
            let connection = try await state.connectClaude()
            try await TerminalCommand.open(ClaudeCodeLauncher.script(executable: executable, folder: folder,
                port: connection.port, key: connection.key, model: alias, allTools: allTools))
        } catch {
            if !alreadyConnected { await state.disconnectClaude() }
            state.notice = error.localizedDescription
        }
    }
}

private struct ClaudeCodeSetup: View {
    let models: [(alias: String, name: String)]
    let start: (String, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: String?
    @State private var allTools = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect Claude Code").font(.headline)
            Picker("Model", selection: Binding(get: { selected ?? models.first?.alias }, set: { selected = $0 })) {
                ForEach(models, id: \.alias) { model in Text(model.name).tag(Optional(model.alias)) }
            }
            Picker("Tools", selection: $allTools) {
                Text("Read files").tag(false)
                Text("Standard Claude Code tools").tag(true)
            }
            Text(allTools ? "Standard tools need more context and may exceed the model’s limit." : "The Read tool keeps the prompt small for local models.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Choose Project…") {
                    if let alias = selected ?? models.first?.alias { start(alias, allTools) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!models.contains { $0.alias == (selected ?? models.first?.alias) })
            }
        }
        .padding(20)
        .frame(minWidth: 360)
    }
}

private struct IntegrationRow<Icon: View, Action: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let icon: Icon
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: 12) {
            icon.frame(width: 40, height: 40).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action.fixedSize()
        }
    }
}

private struct AppGroup<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content
        }
    }
}

private extension View {
    func appCardSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return background(.background, in: shape)
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

private struct ModelsView: View {
    let state: LoopState
    let navigation: WindowNavigation
    private enum Tab: String, CaseIterable { case installed = "Installed", discover = "Discover" }
    private enum Sheet: Identifiable {
        case storage, transcription(URL), details(LocalModel?, CatalogModel?), python(ModelPythonExample)
        var id: String {
            switch self {
            case .details(let local, let catalog): local?.id.uuidString ?? catalog?.id ?? "apple-intelligence"
            case .python(let example): "python-" + example.id.uuidString
            case .storage: "storage"
            case .transcription(let file): file.absoluteString
            }
        }
    }

    @State private var tab = Tab.installed
    @State private var category: CatalogModel.Category?
    @State private var sheet: Sheet?
    @State private var pendingRemoval: LocalModel?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Picker("Library", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                Button("Import Folder…", systemImage: "folder.badge.plus", action: chooseModel)
                    .disabled(!NativeModel.supportsMLX || state.downloadingID != nil)
            }
            if let issue = state.modelDirectoryIssue {
                VStack(alignment: .leading, spacing: 6) {
                    Label(state.modelDirectoryIssueTitle, systemImage: "externaldrive.badge.exclamationmark").font(.headline)
                    Text(issue).font(.callout).foregroundStyle(.secondary)
                    Text(state.modelDirectory.path(percentEncoded: false))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    HStack {
                        Button("Retry") { Task { await state.retryModelDirectory() } }
                        Button("Choose Folder…") { chooseModelDirectory(for: state) }
                            .disabled(state.downloadingID != nil)
                    }
                }
            }
            if tab == .installed {
                Picker("Category", selection: $category) {
                    Text("All categories").tag(nil as CatalogModel.Category?)
                    ForEach(CatalogModel.Category.allCases.filter { category in
                        CatalogModel.all.contains { $0.categories.contains(category) }
                    }, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                }
                .fixedSize()
                if state.hasChatModels {
                    VStack(alignment: .leading, spacing: 4) {
                        if !state.linked {
                            Text("Connect ChatGPT in Apps to use local chat models in Codex.")
                        }
                        Text("Codex loads the model you choose when you send a prompt. To connect another app directly, open the model’s three-dot menu and choose **Start Server**.")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                installedModels
            } else {
                RecommendedModels(state: state, downloadFocus: navigation.downloadFocus) { catalog in
                    sheet = .details(state.mlxModels.first { $0.catalogID == catalog.id }, catalog)
                }
            }
        }
        .padding(24)
        .onChange(of: navigation.downloadFocus, initial: true) { _, focus in
            if focus != nil { tab = .discover }
        }
        .onChange(of: tab) { _, selection in
            if selection == .installed { navigation.downloadFocus = nil }
        }
        .toolbar {
            Button("Refresh Library", systemImage: "arrow.clockwise") { Task { await state.refreshModelLibrary() } }
                .keyboardShortcut("r")
            Button("Manage Storage…", systemImage: "internaldrive") { sheet = .storage }
                .disabled(state.connectionStage != nil)
        }
        .sheet(item: $sheet) { item in
            switch item {
            case .details(let local, let catalog):
                let current = local.flatMap { item in state.models.first { $0.id == item.id } }
                ModelDetails(local: current ?? local, catalog: catalog,
                             available: current.map { state.modelAvailability[$0.id] == true } ?? false)
            case .python(let example):
                let current = state.models.first { $0.id == example.id }.flatMap(ModelPythonExample.init)
                PythonExampleSheet(example: current ?? example,
                                   available: current != nil && state.modelAvailability[example.id] == true)
            case .storage: StorageView(state: state)
            case .transcription(let file): TranscriptionView(state: state, file: file)
            }
        }
        .alert("Move this model to the Trash?", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), presenting: pendingRemoval) { model in
            Button("Move to Trash", role: .destructive) { state.remove(model) }
            Button("Cancel", role: .cancel) {}
        } message: { model in Text(model.libraryName) }
    }

    private var installedModels: some View {
        let models = state.mlxModels.filter { model in category.map { model.categories.contains($0) } ?? true }
        let systemMatches = category == nil || category == .text || (category == .vision && NativeModel.systemSupportsImages) || (category == .audio && NativeModel.systemSupportsSpeech)
        let showSystem = systemMatches && ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 0, patchVersion: 0))
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if showSystem {
                    modelRow(nil)
                }
                ForEach(models) { model in
                    modelRow(model)
                }
                if models.isEmpty {
                    ContentUnavailableView {
                        Label(category.map { "No installed \($0.rawValue.lowercased()) MLX models" } ?? "No installed MLX models", systemImage: "square.3.layers.3d")
                    } description: {
                        if !NativeModel.supportsMLX { Text("MLX models require Apple silicon and macOS 27 or later.") }
                    } actions: {
                        if NativeModel.supportsMLX { Button("Browse Downloads") { tab = .discover } }
                    }
                }
                if category == nil && state.managesCompanionModels {
                    companionModels("Managed by Ollama", models: state.pickerOllamaModels)
                    companionModels("Managed by Llama App", models: state.pickerLlamaModels)
                }
                HuggingFaceDownloadActions(state: state)
            }
            .padding(1)
        }
    }

    @ViewBuilder
    private func companionModels(_ title: String, models: [String]) -> some View {
        if !models.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack { Text(title).font(.headline); ModelTag(title: "Codex picker") }
                Text("Select in Codex and send a prompt. Keep the companion app running.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(models, id: \.self) { Text($0).textSelection(.enabled) }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func modelRow(_ model: LocalModel?) -> some View {
        let selected = (model?.id ?? LoopState.systemID) == state.selectedID
        let isServerActive = selected && state.phase != .stopped
        let title = model?.libraryName ?? "Apple Intelligence"
        let available = model.map { state.modelAvailability[$0.id] == true } ?? (state.systemUnavailable == nil)
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: model.map(symbol(for:)) ?? "apple.intelligence")
                .font(.title2).frame(width: 30).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).font(.headline).lineLimit(2)
                    if model?.kind.supportsChat ?? (state.systemUnavailable == nil) { ModelTag(title: "Codex picker") }
                    if model?.recommendedForPicker == true { ModelTag(title: "Recommended") }
                }
                .accessibilityElement(children: .combine)
                if let model {
                    if let entry = CatalogModel.all.first(where: { $0.id == model.catalogID }) {
                        Text(entry.purpose).font(.callout).foregroundStyle(.secondary)
                    }
                    Text(modelDescription(model)).font(.caption).foregroundStyle(.secondary)
                    if model.kind.usesExternalRuntime {
                        Text("External Python runtime · Use outside Codex").font(.caption).foregroundStyle(.secondary)
                    }
                    if !model.kind.usesExternalRuntime {
                        Text(model.kind.supportsChat ? "Runs in Lit Loop · On demand in Codex when connected" : "Runs in Lit Loop · Transcribe audio outside the Codex picker")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !available {
                        Text(state.modelAvailability[model.id] == nil ? "Checking availability…" : state.unavailableLabel(for: model))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Text(state.systemUnavailable.map { "Managed by macOS · " + $0 } ?? "Managed by macOS · On demand in Codex when connected").font(.caption).foregroundStyle(.secondary)
                    AppleIntelligenceUsageNotice().font(.caption)
                }
                if let status = state.codexStatus(for: model) {
                    Text(status).foregroundStyle(.secondary).font(.caption)
                } else if selected {
                    Text(state.phase == .stopped ? "Selected" : state.runtimeStatus)
                        .foregroundStyle(.secondary).font(.caption)
                }
            }
            Spacer(minLength: 6)
            ModelDetailsButton(name: title) {
                sheet = .details(model, CatalogModel.all.first { $0.id == model?.catalogID })
            }
            if let model, !model.kind.supportsChat, !isServerActive {
                NonCodexStartButton(state: state, model: model, available: available)
            } else if isServerActive {
                if [.starting, .stopping].contains(state.phase) { ProgressView().controlSize(.small) }
                if state.phase == .running && (model?.kind == .audio || (model == nil && NativeModel.systemSupportsSpeech)) {
                    Button("Transcribe File…", action: chooseRecording)
                }
                Button("Stop Server") { Task { await state.requestPickerChange(.stopModel) } }
                    .disabled(state.phase == .stopping || state.integrating || state.connectionStage != nil)
            }
            Menu {
                if model?.kind.usesExternalRuntime != true {
                    if !isServerActive && (model?.kind.supportsChat ?? true) {
                        Button("Start Server") {
                            select(model)
                            if (model?.id ?? LoopState.systemID) == state.selectedID { state.start() }
                        }
                        .help("Start a standalone server for direct API requests. Codex loads chat models automatically.")
                        .disabled(!available || !state.canEditLaunchSettings || state.connectionStage != nil || state.downloadingID != nil)
                    }
                    Button("Select Model") { select(model) }
                        .disabled(selected || !available || !state.canEditLaunchSettings || state.connectionStage != nil || state.downloadingID != nil)
                }
                if let model {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(model.filesToReveal) }
                        .disabled(!available)
                    Divider()
                    if let example = ModelPythonExample(model) {
                        PythonExampleAction(available: available) { sheet = .python(example) }
                        Divider()
                    }
                    Button(model.isManaged ? "Move to Trash…" : "Remove from Library", role: .destructive) {
                        if model.isManaged { pendingRemoval = model } else { state.remove(model) }
                    }
                    .disabled((selected && !state.canEditLaunchSettings) || (model.isManaged && !available))
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Actions for \(title)")
        }
        .padding(14)
        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    private func select(_ model: LocalModel?) {
        if let model { state.select(model) } else { state.selectSystem() }
    }

    private func modelDescription(_ model: LocalModel) -> String {
        var details = ["Apple MLX"] + model.categories.map(\.rawValue).sorted()
        if let catalog = CatalogModel.all.first(where: { $0.id == model.catalogID }) { details += [catalog.variant, catalog.size] }
        return details.joined(separator: " · ")
    }

    private func symbol(for model: LocalModel) -> String {
        switch model.kind {
        case .text: "cpu"
        case .vision: "photo"
        case .audio: "waveform"
        case .embedding: "point.3.connected.trianglepath.dotted"
        case .decision: "list.bullet"
        }
    }

    private func chooseModel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowedContentTypes = [.folder]
        panel.prompt = "Add MLX Model"
        if panel.runModal() == .OK, let file = panel.url {
            state.addModels([file])
            tab = .installed
        }
    }

    private func chooseRecording() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio]
        panel.prompt = "Transcribe"
        if panel.runModal() == .OK, let file = panel.url { sheet = .transcription(file) }
    }
}

private struct TranscriptionView: View {
    let state: LoopState
    let file: URL
    @Environment(\.dismiss) private var dismiss
    @State private var transcript: String?
    @State private var failure: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Transcription").font(.title2.weight(.semibold))
            Text(file.lastPathComponent).foregroundStyle(.secondary)
            if let transcript {
                ScrollView { Text(transcript.isEmpty ? "No speech detected." : transcript).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            } else if let failure {
                Text(failure).foregroundStyle(.secondary)
            } else {
                ProgressView("Transcribing…")
            }
            Spacer()
            HStack {
                if let transcript, !transcript.isEmpty {
                    Button(copied ? "Copied" : "Copy Transcript") {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(transcript, forType: .string)
                    }
                }
                Spacer()
                Button(transcript == nil && failure == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22).frame(width: 450, height: 300)
        .task {
            do { transcript = try await state.transcribe(file) }
            catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}

private struct ModelDiagnostics: View {
    let state: LoopState
    @Environment(\.dismiss) private var dismiss
    @State private var result: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Model Diagnostics").font(.title2.weight(.semibold))
            Text(state.selectionName).foregroundStyle(.secondary)
            Button("Check Model Response") { run(checkTools: false) }.disabled(task != nil)
            Button("Check Codex Tools") { run(checkTools: true) }.disabled(task != nil)
            Text("Check Codex Tools starts a read-only Codex session in a temporary folder.").font(.caption).foregroundStyle(.secondary)
            if task != nil { ProgressView(state.toolCheckStage ?? "Checking response…") }
            if let result { ScrollView { Text(result).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) } }
            Spacer()
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(22).frame(width: 410, height: 260)
        .onDisappear { task?.cancel() }
    }

    private func run(checkTools: Bool) {
        result = nil
        task = Task {
            defer { task = nil }
            do {
                if checkTools {
                    try await state.testTools()
                    result = "The model called the verification tool and used its result."
                } else {
                    result = try await state.test("Reply briefly with a greeting.")
                }
            } catch { if !Task.isCancelled { result = error.localizedDescription } }
        }
    }
}
