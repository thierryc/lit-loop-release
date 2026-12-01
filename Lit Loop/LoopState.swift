import AppKit
import FoundationModels
import Observation

@MainActor
@Observable
final class LoopState {
    enum Phase: Equatable {
        case stopped, starting, running, stopping

        var label: String {
            switch self {
            case .stopped: "Stopped"
            case .starting: "Starting server"
            case .running: "Running"
            case .stopping: "Stopping"
            }
        }
    }

    enum ModelDownloadState: Equatable {
        case downloadingToHub
        case offerModelFolder(String, startWhenReady: Bool)
        case checkingCache
        case downloading(Double)
        case failed(String)
    }

    private static let llamaPreference = "integrations.llama.enabled"
    private(set) var llamaEnabled: Bool
    private var pendingLlamaSelection: Bool?
    var llamaSwitchIsOn: Bool { pendingLlamaSelection ?? (managesCompanionModels && llamaEnabled) }
    private var llamaCatalog: LlamaServerCatalog?

    private func discoverLlamaCatalog() async -> LlamaServerCatalog? {
        guard llamaEnabled, CompanionApp.llama.isRunning(in: NSWorkspace.shared.runningApplications) else { return nil }
        return try? await LlamaServerCatalog.fetch()
    }

    private var ollamaCatalog: URL?
    private var directOllamaEndpoint: URL?
    private(set) var ollamaDetected = false
    private var externalOllamaEnabled = false
    private(set) var pickerOllamaModels: [String] = []
    private(set) var pickerLlamaModels: [String] = []

    private func showCompanionRoutes(_ listener: CodexPickerConnection?) async {
        let routes = await listener?.routing.routes
        pickerOllamaModels = routes?.ollamaModels.sorted() ?? []
        pickerLlamaModels = routes?.llama?.models.map(\.name) ?? []
    }

    func ollamaContextReport() async -> OllamaContextReport {
        let routes = await pickerListener?.routing.routes
        let endpoint = routes?.ollama ?? directOllamaEndpoint
        let catalog = externalOllamaEnabled ? ollamaCatalog : nil
        return await integration.ollamaContextReport(endpoint: endpoint, sharedModels: routes?.ollamaModels, externalCatalog: catalog)
    }

    private var managedOllamaEnabled = false
    private static let ollamaPreference = "integrations.ollama.enabled"
    var managesCompanionModels: Bool { linked && sharedPicker && pickerListener != nil }
    var ollamaEnabled: Bool { managesCompanionModels ? managedOllamaEnabled : externalOllamaEnabled }
    private var pendingOllamaSelection: Bool?
    var ollamaSwitchIsOn: Bool { pendingOllamaSelection ?? ollamaEnabled }
    private(set) var changingOllama = false
    private var restartingChatGPT = false
    private(set) var ollamaMessage: String?
    private var pickerInspection: Task<Void, Never>?
    @ObservationIgnored private var catalogMonitor: Task<Void, Never>?
    private var shutdownTask: Task<Bool, Never>?

    private(set) var connectionStage: String?
    private(set) var toolCheckStage: String?
    var connectionActivity: String? {
        if shutdownTask != nil { return "Closing Lit Loop…" }
        if let toolCheckStage { return toolCheckStage }
        if let connectionStage { return connectionStage }
        return integrating ? "Disconnecting from Codex…" : nil
    }
    private var connectionOperationInProgress: Bool {
        connectionStage != nil || integrating || changingClaude || changingOllama || restartingChatGPT || pickerInspection != nil
    }
    var canChangeConnection: Bool {
        shutdownTask == nil && toolCheckStage == nil && !connectionOperationInProgress && downloadingID == nil && phase != .starting && phase != .stopping
    }
    var hasCodexConnectionToRestore: Bool { linked || integrating }
    var keepsCodexPickerOnQuit: Bool { linked && integration.usesBackgroundPicker }
    static let systemID = UUID(uuidString: "FB8CB70C-D06D-472E-A547-4C198D7F8E90")!
    @ObservationIgnored private var bridgeTask: Task<Void, Never>?
    private var bridgeKey = ""
    @ObservationIgnored private var toolCheck: Task<Void, Error>?
    var checkingTools: Bool { toolCheckStage != nil }
    var nativeAlias: String { selectedModel?.alias ?? "lit-loop-apple" }
    private let library = ServingLibrary()
    private let mlxQueue = MLXRequestQueue()
    @ObservationIgnored private var libraryListener: Task<Void, Never>?
    private var libraryConnection: (endpoint: URL, key: String)?
    private var libraryActive: Bool { libraryListener != nil || claudeListener != nil }
    private var claudeListener: Task<Void, Never>?
    private(set) var claudeConnection: (port: Int, key: String)?
    private(set) var changingClaude = false

    var claudeModels: [(alias: String, name: String)] {
        var available: [(alias: String, name: String)] = systemUnavailable == nil ? [("lit-loop-apple", "Apple Intelligence")] : []
        if NativeModel.supportsMLX {
            available += mlxModels.filter { $0.kind.supportsChat && modelAvailability[$0.id] == true }.map { ($0.alias, $0.libraryName) }
        }
        return available
    }

    func connectClaude() async throws -> (port: Int, key: String) {
        if let claudeConnection { return claudeConnection }
        guard canChangeConnection else { throw LoopError("Wait for the current operation to finish.") }
        changingClaude = true
        defer { changingClaude = false }
        syncLibrary()
        guard !library.entries.isEmpty else { throw LoopError("Enable Apple Intelligence or install an MLX chat model first.") }
        let key = UUID().uuidString + UUID().uuidString
        let gateway = ClaudeGateway(library: library, key: key)
        let (ports, ready) = AsyncThrowingStream<Int, Error>.makeStream()
        let listener = Task {
            do { try await gateway.run { ready.yield($0); ready.finish() } }
            catch { ready.finish(throwing: error) }
            ready.finish()
        }
        claudeListener = listener
        do {
            for try await port in ports {
                claudeConnection = (port, key)
                return (port, key)
            }
            throw LoopError("The Claude Code connection closed before it was ready.")
        } catch {
            await disconnectClaude()
            throw error
        }
    }

    func disconnectClaude() async {
        let listener = claudeListener
        claudeListener = nil
        claudeConnection = nil
        listener?.cancel()
        await closeUnusedLibrary()
        await listener?.value
    }
    private(set) var modelAvailability: [UUID: Bool] = [:]
    var hasChatModels: Bool {
        systemUnavailable == nil || (NativeModel.supportsMLX && mlxModels.contains { $0.kind.supportsChat && modelAvailability[$0.id] == true })
    }

    func codexStatus(for model: LocalModel?) -> String? {
        guard linked, let entry = library.entry(model?.alias ?? "lit-loop-apple") else { return nil }
        if model == nil { return "Available in Codex" }
        return entry.runtime.status
    }

    private var native: ModelRuntime?
    private(set) var idleMinutes: Int
    private(set) var networkMode: InferenceNetworkMode
    private var lanIP: String?
    private(set) var tailscaleIP: String?
    var tailscaleAvailable: Bool { tailscaleIP != nil }
    @ObservationIgnored private var networkMonitor: Task<Void, Never>?
    @ObservationIgnored private var externalBridge: Task<Void, Never>?
    private var boundExternalIP: String?
    var runtimeStatus: String {
        guard phase == .running, let native else { return phase.label }
        if prefersSystem { return "Ready · Managed by macOS" }
        return native.status
    }
    var clientConnectionText: String? {
        guard phase == .running, !bridgeKey.isEmpty else { return nil }
        let host: String
        switch networkMode {
        case .local: host = "127.0.0.1"
        case .lan: guard let address = lanIP else { return nil }; host = address
        case .tailscale: guard let address = boundExternalIP else { return nil }; host = address
        }
        return "Endpoint: http://\(host):\(port)/v1\nModel: \(nativeAlias)\nAuthorization: Bearer \(bridgeKey)"
    }
    @ObservationIgnored private var generation: Task<String, Error>?
    var prefersSystem: Bool { selectedID == Self.systemID }
    var isNative: Bool { prefersSystem || selectedModel?.isMLX == true }
    var selectionName: String { prefersSystem ? "Apple Intelligence" : selectedModel?.libraryName ?? "Choose a model" }
    var systemUnavailable = NativeModel.systemUnavailable

    let loginItem: LoginItemSetting
    private let hardware = MacHardware()
    private let defaults: UserDefaults
    @ObservationIgnored private let integration: CodexIntegration
    private let findCodexExecutable: @Sendable () -> URL?
    @ObservationIgnored private var processMonitor: Task<Void, Never>?

    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var downloadAttempt: UUID?
    private(set) var downloads: [String: ModelDownloadState] = [:]
    private(set) var downloadingID: String?
    private(set) var linkedDownload: CatalogModel?
    private(set) var models: [LocalModel] = []
    let hubCacheDirectory: URL
    private let findHubCLI: @Sendable () -> URL?
    private static let cachePreference = "models.saveDownloadsToHub"
    private(set) var saveDownloadsToHub: Bool

    func setSaveDownloadsToHub(_ enabled: Bool) {
        saveDownloadsToHub = enabled
        defaults.set(enabled, forKey: Self.cachePreference)
    }
    let defaultModelDirectory: URL
    private let visionRuntimeDirectory: URL
    private(set) var modelDirectory = ModelDownloads.root
    private(set) var modelDirectoryIssue: String?
    var canRestoreDefaultModelDirectory: Bool {
        modelDirectoryIssue != nil || modelDirectory.standardizedFileURL != defaultModelDirectory.standardizedFileURL
    }
    private var volumes: ModelVolumeSnapshot?
    var modelDirectoryIssueTitle: String {
        if let selected = folderSelection?.active, volumes?.isDisconnected(selected.url, volumeID: selected.volume) == true {
            return "Models drive is disconnected"
        }
        return "Models folder is unavailable"
    }
    func unavailableLabel(for model: LocalModel) -> String {
        if volumes?.isDisconnected(model.file, volumeID: model.volumeID) == true { return "Drive disconnected" }
        return model.isSharedSnapshot ? "Cache files missing · Download this model again" : "Folder unavailable"
    }

    private var folderSelection: ModelDirectorySelection?
    private var directorySettingsUnreadable = false
    private let libraryOwner: UUID
    private var discoveryRevision = 0
    private var hiddenModelReferences: Set<String> = []
    var managedModelRoots: [URL] {
        Self.managedRoots(selection: folderSelection, defaultRoot: defaultModelDirectory)
    }

    private nonisolated static func managedRoots(selection: ModelDirectorySelection?, defaultRoot: URL) -> [URL] {
        let locations = (selection?.previous ?? []) + [selection?.active].compactMap { $0 }
        return [defaultRoot] + locations.compactMap { try? $0.resolve() }.map {
            ModelDirectory.managedRoot(in: $0, defaultRoot: defaultRoot)
        }
    }
    private(set) var selectedID: UUID?
    private(set) var phase: Phase = .stopped
    private(set) var integrating = false
    @ObservationIgnored private var pickerListener: CodexPickerConnection?
    private(set) var sharedPicker = false
    private(set) var newChatProvider: String?
    private(set) var linked = false
    private(set) var port: Int
    var notice: String?

    var recommended: [CatalogModel] {
        guard NativeModel.supportsMLX else { return [] }
        return CatalogModel.all.filter { $0.kind.usesExternalRuntime || $0.requiresManagedVisionRuntime || suggestedContext(for: $0) != nil }
    }

    var mlxModels: [LocalModel] {
        _ = discoveryRevision // Recheck mounted-volume availability when the library refreshes.
        return models.filter(\.isMLX)
    }

    private var initialSelection: UUID? {
        if systemUnavailable == nil { return Self.systemID }
        if NativeModel.supportsMLX, let first = mlxModels.first(where: { !$0.kind.usesExternalRuntime }) { return first.id }
        if #available(macOS 26, *) { return Self.systemID }
        return nil
    }

    var selectedModel: LocalModel? { models.first { $0.id == selectedID } }
    var endpoint: URL { LocalResponsesClient.endpoint(port: port) }
    var canEditLaunchSettings: Bool { shutdownTask == nil && phase == .stopped && !integrating && connectionStage == nil && !checkingTools }
    var canStart: Bool {
        guard shutdownTask == nil, phase == .stopped else { return false }
        if prefersSystem { return systemUnavailable == nil }
        if let selectedModel, selectedModel.isMLX { return NativeModel.supportsMLX && !selectedModel.kind.usesExternalRuntime && selectedModel.isAvailable }
        return false
    }
    var chatGPTURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: CodexIntegration.bundleIdentifier)
    }

    init(defaults: UserDefaults = .standard, integration: CodexIntegration = .init(),
         defaultModelDirectory: URL = ModelDownloads.root, hubCacheDirectory: URL = HuggingFaceCache.hubDirectory(),
         visionRuntimeDirectory: URL = LoopPaths.visionRuntime,
         findHubCLI: @escaping @Sendable () -> URL? = { HuggingFaceCache.executable() },
         loginItem: LoginItemSetting = .init(),
         findCodexExecutable: @escaping @Sendable () -> URL? = { LoopState.codexExecutable() }) {
        self.findHubCLI = findHubCLI
        self.findCodexExecutable = findCodexExecutable
        self.saveDownloadsToHub = defaults.bool(forKey: Self.cachePreference)
        self.hubCacheDirectory = hubCacheDirectory
        self.loginItem = loginItem
        self.defaultModelDirectory = defaultModelDirectory
        self.visionRuntimeDirectory = visionRuntimeDirectory
        let minutes = defaults.integer(forKey: "runtime.idleMinutes")
        self.idleMinutes = [5, 15, 60].contains(minutes) ? minutes : 0
        self.networkMode = defaults.string(forKey: "runtime.networkMode").flatMap(InferenceNetworkMode.init(rawValue:)) ?? .local
        self.integration = integration
        self.defaults = defaults
        llamaEnabled = defaults.bool(forKey: Self.llamaPreference)
        libraryOwner = defaults.string(forKey: "models.owner").flatMap(UUID.init(uuidString:)) ?? UUID()
        let savedPort = defaults.integer(forKey: "port")
        self.port = (1024...65535).contains(savedPort) ? savedPort : 18080
        if let data = defaults.data(forKey: "models"),
           let saved = try? JSONDecoder().decode([LocalModel].self, from: data) {
            models = saved
        }
        if let data = defaults.data(forKey: "models.directory") {
            do {
                let selection = try JSONDecoder().decode(ModelDirectorySelection.self, from: data)
                folderSelection = selection
                modelDirectory = selection.active?.url ?? defaultModelDirectory
            } catch { directorySettingsUnreadable = true }
        }
        hiddenModelReferences = Set(defaults.stringArray(forKey: "models.hiddenReferences") ?? [])
        _ = resolveModelDirectory()
        selectedID = defaults.string(forKey: "selectedModel").flatMap(UUID.init(uuidString:))
        if !isNative || selectedModel?.kind.usesExternalRuntime == true {
            selectedID = initialSelection
        }
        linked = integration.hasSettings
        sharedPicker = integration.usesSharedPicker
    }

    func startCatalogMonitor() {
        guard catalogMonitor == nil, shutdownTask == nil else { return }
        networkMonitor = Task { [weak self] in
            while !Task.isCancelled {
                let ip = await InferenceNetwork.tailscaleAddress()
                guard !Task.isCancelled, let self else { return }
                if self.tailscaleIP != ip { self.tailscaleIP = ip }
                if self.networkMode == .lan {
                    let address = await Task.detached(priority: .utility) { InferenceNetwork.lanAddress }.value
                    if self.lanIP != address { self.lanIP = address }
                }
                if self.phase == .running && self.networkMode == .tailscale && ip != self.boundExternalIP {
                    self.externalBridge?.cancel()
                    await self.externalBridge?.value
                    self.externalBridge = nil
                    self.boundExternalIP = nil
                    guard !Task.isCancelled else { return }
                    if let ip, let native = self.native {
                        do { try await self.startExternalListener(native, ip: ip) }
                        catch { self.notice = error.localizedDescription }
                    }
                }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
        catalogMonitor = Task { [weak self] in
            if let self, self.shutdownTask == nil, self.linked, self.libraryListener == nil {
                if self.integration.usesBackgroundPicker {
                    self.connectionStage = "Restoring access to local models…"
                    await self.changeIntegration(true, resumingBackground: true)
                    if self.pickerListener == nil, !self.integration.backgroundHasOtherModelServer,
                       !(await self.integration.hasActiveRecordedConnection()) {
                        let resumeFailure = self.notice
                        await self.changeIntegration(false, refreshCompanions: false)
                        self.notice = self.notice ?? resumeFailure
                    }
                } else {
                    self.connectionStage = "Recovering Codex settings…"
                    await self.changeIntegration(false, refreshCompanions: false)
                }
                self.connectionStage = nil
            }
            var previous: [URL: Date]?
            var published: [LocalModelDescriptor]?
            while !Task.isCancelled {
                if let self, self.canChangeConnection {
                    let integration = self.integration, catalog = self.ollamaCatalog, findExecutable = self.findCodexExecutable
                    let dates = await Task.detached(priority: .utility) { () -> [URL: Date]? in
                        guard let executable = findExecutable() else { return nil }
                        var dates: [URL: Date] = [:]
                        for url in integration.watchedFiles(executable: executable, ollamaCatalog: catalog) {
                            dates[url] = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                        }
                        return dates
                    }.value
                    guard !Task.isCancelled else { return }
                    if self.libraryActive {
                        let onDeviceAvailable = NativeModel.systemUnavailable == nil
                        let cloudAvailable = onDeviceAvailable && NativeModel.privateCloudComputeAvailable
                        if onDeviceAvailable != (self.library.entry(NativeModel.onDeviceAlias) != nil) ||
                            cloudAvailable != (self.library.entry(NativeModel.privateCloudComputeAlias) != nil) {
                            self.syncLibrary()
                        }
                    }
                    let descriptors = self.library.descriptors
                    let previousCompanion = self.llamaCatalog
                    let companion = self.sharedPicker ? await self.discoverLlamaCatalog() : nil
                    if let dates, self.canChangeConnection, self.llamaCatalog == previousCompanion, previous != dates || published != descriptors || companion != self.llamaCatalog {
                        self.llamaCatalog = self.llamaEnabled ? companion : nil
                        previous = dates
                        published = descriptors
                        await self.refreshPickerConfiguration()
                    }
                }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    func menuOpened() async { await refreshPickerConfiguration() }

    func dismissOllamaMessage() { ollamaMessage = nil }

    private func refreshPickerConfiguration() async {
        guard canChangeConnection else { return }
        let inspection = Task {
            defer { pickerInspection = nil }
            await inspectPickerConfiguration()
        }
        pickerInspection = inspection
        await inspection.value
    }

    private func inspectPickerConfiguration() async {
        systemUnavailable = NativeModel.systemUnavailable
        guard let executable = await Task.detached(operation: findCodexExecutable).value else { return }
        let integration = self.integration
        do {
            let status = try await Task.detached { try integration.ollamaStatus(executable: executable) }.value
            ollamaCatalog = status.pickerCatalog
            ollamaDetected = status.hasConfiguration
            externalOllamaEnabled = status.connected
            directOllamaEndpoint = status.connected ? status.endpoint : nil
            let includeOllama = defaults.object(forKey: Self.ollamaPreference) as? Bool ?? managedOllamaEnabled
            if try await updateActivePicker(executable: executable, includeOllama: includeOllama) {
                ollamaMessage = "Reopen Codex to load the updated model list."
            }
            if let pickerListener { managedOllamaEnabled = !(await pickerListener.routing.routes).ollamaModels.isEmpty }
        } catch {
            let reason = error.localizedDescription
            guard pickerListener != nil else { return }
            await changeIntegration(false)
            notice = [reason, notice].compactMap { $0 }.joined(separator: " ")
            ollamaMessage = reason
        }
    }

    private func updateActivePicker(executable: URL, includeOllama: Bool, requireModels: Bool = false) async throws -> Bool {
        guard let listener = pickerListener else { return false }
        let integration = self.integration, models = library.descriptors, llama = llamaCatalog
        let changed = try await Task.detached {
            try await integration.refreshPicker(executable: executable, models: models,
                                                includeOllama: includeOllama, llama: llama, listener: listener, requireOllamaModels: requireModels)
        }.value
        await showCompanionRoutes(listener)
        return changed
    }

    private func setManagedOllama(_ enabled: Bool) async -> Bool {
        guard managesCompanionModels, ollamaDetected, canChangeConnection, let exe = findCodexExecutable() else { return false }
        changingOllama = true
        defer { changingOllama = false }
        do {
            _ = try await updateActivePicker(executable: exe, includeOllama: enabled, requireModels: enabled)
            managedOllamaEnabled = enabled
            defaults.set(enabled, forKey: Self.ollamaPreference)
            ollamaMessage = enabled ? "Ollama configuration is enabled." : nil
            return true
        } catch {
            ollamaMessage = error.localizedDescription
            return false
        }
    }

    private func setManagedLlama(_ enabled: Bool) async -> Bool {
        guard managesCompanionModels, canChangeConnection, let exe = findCodexExecutable() else { return false }
        connectionStage = "Updating llama.cpp models…"
        let previous = llamaCatalog
        defer { connectionStage = nil }
        do {
            if enabled {
                guard CompanionApp.llama.isRunning(in: NSWorkspace.shared.runningApplications) else {
                    throw LoopError("Open Llama App before adding its models.")
                }
                let catalog = try await LlamaServerCatalog.fetch()
                guard !catalog.models.isEmpty else { throw LoopError("Install a chat model in Llama App first.") }
                llamaCatalog = catalog
            } else {
                llamaCatalog = nil
            }
            _ = try await updateActivePicker(executable: exe, includeOllama: ollamaEnabled)
            llamaEnabled = enabled
            defaults.set(enabled, forKey: Self.llamaPreference)
            return true
        } catch {
            llamaCatalog = previous
            notice = error.localizedDescription
            return false
        }
    }

    func suggestedContext(for model: CatalogModel) -> Int? {
        model.suggestedContext(memory: hardware.memory, appleSilicon: hardware.appleSilicon)
    }

    func setModelDirectory(_ folder: URL) throws {
        guard downloadingID == nil else { throw LoopError("Finish or cancel the download before changing folders.") }
        let useDefault = folder.resolvingSymlinksInPath().standardizedFileURL == defaultModelDirectory.resolvingSymlinksInPath().standardizedFileURL
        let location = useDefault ? nil : try ModelDirectory(folder)
        let destination = location?.url ?? defaultModelDirectory
        let previous = (folderSelection?.previous ?? []) + [folderSelection?.active].compactMap { $0 }
        let unique = previous.filter { $0.url != destination && (useDefault || (try? $0.resolve()) != destination) }
        let selection = ModelDirectorySelection(active: location, previous: unique)
        defaults.set(try JSONEncoder().encode(selection), forKey: "models.directory")
        folderSelection = selection
        directorySettingsUnreadable = false
        modelDirectory = destination
        modelDirectoryIssue = nil
        discoveryRevision += 1
        let ticket = discoveryRevision
        Task {
            guard ticket == discoveryRevision else { return }
            await refreshModelLibrary()
        }
    }

    @discardableResult
    private func resolveModelDirectory() -> URL? {
        let folder = Self.resolvedRoot(folderSelection, unreadable: directorySettingsUnreadable, defaultRoot: defaultModelDirectory)
        updateDirectoryStatus(folder)
        return folder
    }

    private nonisolated static func resolvedRoot(_ selection: ModelDirectorySelection?, unreadable: Bool, defaultRoot: URL) -> URL? {
        guard !unreadable else { return nil }
        guard let active = selection?.active else { return defaultRoot }
        return try? active.resolve()
    }

    private func updateDirectoryStatus(_ folder: URL?) {
        if let folder {
            if modelDirectory != folder { modelDirectory = folder }
            if modelDirectoryIssue != nil { modelDirectoryIssue = nil }
        } else {
            modelDirectoryIssue = "Reconnect the drive or restore access to the folder, then retry. You can also choose another folder."
        }
    }

    func retryModelDirectory() async { await refreshModelLibrary() }

    func refreshModelLibrary() async {
        discoveryRevision += 1
        let ticket = discoveryRevision
        let records = models, owner = libraryOwner
        let selection = folderSelection, defaultRoot = defaultModelDirectory, unreadable = directorySettingsUnreadable
        let (root, refreshed, found, availability, mountedVolumes) = await Task.detached(priority: .utility) {
            let root = Self.resolvedRoot(selection, unreadable: unreadable, defaultRoot: defaultRoot)
            let managed = Self.managedRoots(selection: selection, defaultRoot: defaultRoot)
            var refreshed = records
            for i in refreshed.indices { refreshed[i].refreshLocation() }
            let availability = Dictionary(refreshed.map { ($0.id, $0.isAvailable) }, uniquingKeysWith: { _, last in last })
            let registered = Set(refreshed.filter { availability[$0.id] == true }.map { $0.file.resolvingSymlinksInPath() })
            let recovered = ModelDownloads.recovered(in: managed, owner: owner, registered: registered)
            let shared = refreshed.filter(\.isSharedSnapshot).map { $0.file.resolvingSymlinksInPath() }
            let known = registered.union(shared).union(recovered.map { $0.file.resolvingSymlinksInPath() })
            let discovered = root.map { ModelDiscovery.scan($0, excluding: known) } ?? []
            return (root, refreshed, recovered + discovered, availability, ModelVolumeSnapshot())
        }.value
        guard ticket == discoveryRevision else { return }
        updateDirectoryStatus(root)
        volumes = mountedVolumes
        var updated = models
        var available = modelAvailability
        for (original, record) in zip(records, refreshed) {
            if let index = updated.firstIndex(where: { $0.id == record.id }), updated[index] == original {
                updated[index] = record
                available[record.id] = availability[record.id]
            }
        }
        var keys = Set(updated.map(\.referenceKey))
        var paths = Set(updated.filter { available[$0.id] == true }.map { $0.file.resolvingSymlinksInPath() })
        for record in found where !hiddenModelReferences.contains(record.referenceKey) &&
            !hiddenModelReferences.contains(record.file.resolvingSymlinksInPath().path) &&
            !keys.contains(record.referenceKey) && !paths.contains(record.file.resolvingSymlinksInPath()) {
            updated.append(record)
            available[record.id] = true
            keys.insert(record.referenceKey)
            paths.insert(record.file.resolvingSymlinksInPath())
        }
        if available != modelAvailability { modelAvailability = available }
        if updated != models { models = updated; saveModels() }
        else if libraryActive { syncLibrary() }
    }

    func isInstalled(_ model: CatalogModel) -> Bool {
        models.contains { record in
            record.catalogID == model.id && (!record.isSharedSnapshot || (modelAvailability[record.id] ?? record.isAvailable))
        }
    }

    func mayInstall(_ model: CatalogModel) -> Bool {
        !isInstalled(model) && (selectedModel?.catalogID != model.id || canEditLaunchSettings)
    }

    func install(_ model: CatalogModel, startWhenReady: Bool = false) {
        guard recommended.contains(where: { $0.id == model.id }) else { return }
        _ = beginDownload(model, startWhenReady: startWhenReady)
    }

    func openCatalogDownload(_ url: URL) throws -> CatalogModel {
        let model = try CatalogModel.model(forDownloadURL: url)
        guard NativeModel.supportsMLX else {
            throw LoopError("MLX models require Apple silicon and macOS 27 or later.")
        }
        guard recommended.contains(where: { $0.id == model.id }) else {
            throw LoopError("“" + model.name + "” needs more unified memory on this Mac.")
        }
        if isInstalled(model) || downloadingID == model.id { return model }
        if downloadingID != nil { throw LoopError("Finish the current download, then open the model link again.") }
        // A repeated link should preserve an offer to use a different download folder.
        if case .offerModelFolder = downloads[model.id] { return model }
        guard beginDownload(model, startWhenReady: false) else {
            throw LoopError("“" + model.name + "” is currently unavailable.")
        }
        return model
    }

    func downloadFromLink(_ link: String) async throws {
        let model = try await HuggingFaceModelLink(link).resolve()
        try Task.checkCancellation()
        if isInstalled(model) { throw LoopError("“" + model.name + "” is already installed.") }
        if downloadingID != nil { throw LoopError("Finish the current download before starting another.") }
        guard NativeModel.supportsMLX, beginDownload(model, startWhenReady: false) else {
            throw LoopError(modelDirectoryIssue ?? "This download is currently unavailable.")
        }
        linkedDownload = model
    }

    func useModelFolder(for model: CatalogModel) {
        guard case .offerModelFolder(_, let start) = downloads[model.id] else { return }
        _ = beginDownload(model, startWhenReady: start, useModelFolder: true)
    }

    private func beginDownload(_ model: CatalogModel, startWhenReady: Bool, useModelFolder: Bool = false) -> Bool {
        guard shutdownTask == nil, downloadingID == nil, mayInstall(model) else { return false }
        defaults.set(libraryOwner.uuidString, forKey: "models.owner")
        // A repaired snapshot keeps its original picker alias, including after a one-time folder fallback.
        let replacementID = models.first { $0.catalogID == model.id && $0.isSharedSnapshot }?.id
        let useHub = saveDownloadsToHub && !useModelFolder
        if useHub {
            // A user can also select their Hub cache as a discovery folder. A scan must
            // never register a partial snapshot, even after cancellation or a relaunch.
            let snapshot = HuggingFaceCache.snapshotDirectory(model, hub: hubCacheDirectory)
            if hiddenModelReferences.insert(snapshot.path).inserted {
                defaults.set(Array(hiddenModelReferences), forKey: "models.hiddenReferences")
            }
        }
        let attempt = UUID()
        downloadAttempt = attempt
        downloadingID = model.id
        downloads[model.id] = .checkingCache
        downloadTask = Task { [self] in
            defer {
                downloadingID = nil
                downloadAttempt = nil
                downloadTask = nil
            }
            do {
                var installed: LocalModel
                if let cached = try await HuggingFaceCache.verifiedModel(model, hub: hubCacheDirectory,
                                                                        modelsFolder: modelDirectoryIssue == nil ? modelDirectory : nil) {
                    try Task.checkCancellation()
                    installed = cached
                } else if useHub {
                    downloads[model.id] = .downloadingToHub
                    let findCLI = findHubCLI
                    let cli = await Task.detached(priority: .utility) { findCLI() }.value
                    installed = try await HuggingFaceCache.download(model, hub: hubCacheDirectory, executable: cli)
                    try Task.checkCancellation()
                } else {
                    try Task.checkCancellation()
                    guard let folder = resolveModelDirectory() else {
                        throw LoopError(modelDirectoryIssue ?? "The download folder is unavailable.")
                    }
                    let destination = ModelDirectory.managedRoot(in: folder, defaultRoot: defaultModelDirectory)
                    downloads[model.id] = .downloading(0)
                    installed = try await ModelDownloads.install(model, root: destination, owner: libraryOwner, id: replacementID ?? UUID()) { [weak self] fraction in
                        Task { @MainActor [weak self] in
                            guard let self, self.downloadAttempt == attempt,
                                  case .downloading(let previous) = self.downloads[model.id] else { return }
                            self.downloads[model.id] = .downloading(max(previous, fraction))
                        }
                    }
                }
                if let index = models.firstIndex(where: { $0.id == replacementID || $0.referenceKey == installed.referenceKey }) {
                    if installed.isManaged {
                        // A volume scan can discover our new folder before the receipt is registered.
                        if selectedID == models[index].id { selectedID = installed.id }
                        modelAvailability[models[index].id] = nil
                    } else {
                        // Keep an already imported snapshot's Codex alias and selection.
                        installed = installed.keepingLibraryID(models[index].id)
                    }
                    models[index] = installed
                } else { models.append(installed) }
                unhide(installed.referenceKey)
                unhide(installed.file.resolvingSymlinksInPath().path)
                modelAvailability[installed.id] = true
                saveModels()
                downloads[model.id] = nil
                if startWhenReady { await startInstalledModel(installed) }
            } catch let issue as HuggingFaceCache.Unavailable {
                downloads[model.id] = Task.isCancelled ? nil : .offerModelFolder(issue.reason, startWhenReady: startWhenReady)
            } catch {
                var message = error.localizedDescription
                if !useHub, resolveModelDirectory() == nil { message = modelDirectoryIssue ?? message }
                downloads[model.id] = Task.isCancelled ? nil : .failed(message)
            }
        }
        return true
    }

    func cancelDownload() { downloadTask?.cancel() }

    private func unhide(_ reference: String) {
        if hiddenModelReferences.remove(reference) != nil {
            defaults.set(Array(hiddenModelReferences), forKey: "models.hiddenReferences")
        }
    }

    func addModels(_ files: [URL]) {
        for file in files {
            do {
                guard NativeModel.supportsMLX, file.pathExtension.lowercased() != "gguf" else {
                    throw LoopError(file.pathExtension.lowercased() == "gguf" ? "Open GGUF models in Llama App." : "MLX requires Apple silicon and macOS 27 or later.")
                }
                let model = try LocalModel(file: file)
                guard model.isMLX else { throw LoopError("Choose an MLX model folder.") }
                unhide(model.referenceKey)
                let target = model.file.resolvingSymlinksInPath()
                unhide(target.path)
                if let existing = models.first(where: { $0.referenceKey == model.referenceKey ||
                    ($0.isAvailable && $0.file.resolvingSymlinksInPath() == target) }) {
                    if canEditLaunchSettings && !existing.kind.usesExternalRuntime { selectedID = existing.id }
                    continue
                }
                models.append(model)
                modelAvailability[model.id] = true
                if canEditLaunchSettings && !model.kind.usesExternalRuntime { selectedID = model.id }
            } catch {
                notice = error.localizedDescription
            }
        }
        saveModels()
    }

    func selectSystem() {
        guard canEditLaunchSettings else { return }
        selectedID = Self.systemID
        saveModels()
    }

    func select(_ model: LocalModel) {
        guard canEditLaunchSettings, model.isMLX, !model.kind.usesExternalRuntime else { return }
        selectedID = model.id
        saveModels()
    }

    func remove(_ model: LocalModel) {
        guard model.id != selectedID || canEditLaunchSettings else { return }
        if model.isManaged {
            do {
                try ModelDownloads.trash(model, managedRoots: managedModelRoots)
            } catch {
                notice = error.localizedDescription
                return
            }
        }
        if model.isMLX && !model.isManaged {
            hiddenModelReferences.insert(model.referenceKey)
            if model.isSharedSnapshot { hiddenModelReferences.insert(model.file.resolvingSymlinksInPath().path) }
            defaults.set(Array(hiddenModelReferences), forKey: "models.hiddenReferences")
        }
        models.removeAll { $0.id == model.id }
        modelAvailability[model.id] = nil
        if selectedID == model.id { selectedID = initialSelection }
        saveModels()
    }

    func savePort(_ port: Int) {
        guard canEditLaunchSettings, (1024...65535).contains(port) else { return }
        self.port = port
        defaults.set(port, forKey: "port")
    }

    private var idleDelay: Duration? { idleMinutes == 0 ? nil : .seconds(idleMinutes * 60) }

    func setIdleMinutes(_ minutes: Int) {
        guard [0, 5, 15, 60].contains(minutes) else { return }
        idleMinutes = minutes
        defaults.set(minutes, forKey: "runtime.idleMinutes")
        native?.setIdleDelay(idleDelay)
        for entry in library.entries { entry.runtime.setIdleDelay(idleDelay) }
    }

    func setNetworkMode(_ mode: InferenceNetworkMode) {
        guard canEditLaunchSettings, mode != .tailscale || tailscaleAvailable else { return }
        networkMode = mode
        defaults.set(mode.rawValue, forKey: "runtime.networkMode")
    }

    private func describe(_ model: LocalModel?) throws -> LocalModelDescriptor {
        if let model {
            guard !model.kind.usesExternalRuntime else { throw LoopError("Use this model folder with its dedicated MLX runtime.") }
            guard model.isMLX, NativeModel.supportsMLX, model.isAvailable else { throw LoopError("Model folder unavailable.") }
            let context = model.kind == .audio ? 0 : NativeModel.mlxContextLimit(declared: ModelFileMetadata.read(model.file).context)
            return .init(alias: model.alias, name: model.libraryName, context: context,
                         supportsImages: model.kind == .vision, supportsAudio: model.kind == .audio)
        }
        guard #available(macOS 26, *), NativeModel.systemUnavailable == nil else {
            throw LoopError(NativeModel.systemUnavailable ?? "Apple Intelligence is unavailable.")
        }
        return .init(alias: NativeModel.onDeviceAlias, name: "Apple Intelligence", context: SystemLanguageModel.default.contextSize,
                     supportsImages: NativeModel.systemSupportsImages, supportsAudio: NativeModel.systemSupportsSpeech)
    }

    private func makeRuntime(_ model: LocalModel?, descriptor: LocalModelDescriptor) -> ModelRuntime {
        let visionRuntimeDirectory = self.visionRuntimeDirectory
        return ModelRuntime(descriptor: descriptor, queue: model == nil ? nil : mlxQueue, idleDelay: idleDelay) {
            if var model {
                model.refreshLocation()
                guard model.isAvailable else {
                    throw LoopError(model.isSharedSnapshot ? "Reconnect the cache drive or download the complete model snapshot again." :
                                        "Reconnect the drive containing this model, then retry.")
                }
                if model.kind == .audio { return try await .speech(folder: model.file) }
                return try await .load(folder: model.file, visionRuntimeDirectory: visionRuntimeDirectory)
            }
            if #available(macOS 26, *) {
                return try .system(allowPrivateCloudCompute: descriptor.alias == NativeModel.privateCloudComputeAlias)
            }
            throw LoopError("Apple Intelligence requires macOS 26.")
        }
    }

    private func syncLibrary() {
        systemUnavailable = NativeModel.systemUnavailable
        let candidates: [LocalModel?] = [nil] + mlxModels.filter { $0.kind.supportsChat && $0.isAvailable }.map(Optional.some)
        var entries = candidates.compactMap { model -> ServingLibrary.Entry? in
            guard let descriptor = try? describe(model) else { return nil }
            if let old = library.entry(descriptor.alias), old.descriptor == descriptor { return old }
            let runtime = (descriptor.alias == nativeAlias ? native : nil) ?? makeRuntime(model, descriptor: descriptor)
            return .init(descriptor: descriptor, runtime: runtime)
        }
        if entries.first?.descriptor.alias == NativeModel.onDeviceAlias, NativeModel.privateCloudComputeAvailable {
            let descriptor = LocalModelDescriptor(alias: NativeModel.privateCloudComputeAlias,
                                                  name: "Apple Intelligence (On-Device or Private Cloud Compute)",
                                                  context: NativeModel.privateCloudComputeContext,
                                                  supportsImages: NativeModel.systemSupportsImages,
                                                  supportsAudio: NativeModel.systemSupportsSpeech)
            let existing = library.entry(descriptor.alias)
            let entry = existing.flatMap { $0.descriptor == descriptor ? $0 : nil }
                ?? ServingLibrary.Entry(descriptor: descriptor, runtime: makeRuntime(nil, descriptor: descriptor))
            entries.insert(entry, at: 1)
        }
        guard entries.map(\.descriptor) != library.descriptors else { return }
        let retired = library.entries.filter { old in old.runtime !== native && !entries.contains { $0.runtime === old.runtime } }
        library.entries = entries
        for entry in retired { Task { await entry.runtime.close() } }
    }

    private func startLibrary() async throws -> (URL, String) {
        syncLibrary()
        guard !library.entries.isEmpty else { throw LoopError("No local chat models are available.") }
        let key = UUID().uuidString + UUID().uuidString
        let (ports, signal) = AsyncThrowingStream<Int, Error>.makeStream()
        let bridge = NativeBridge(alias: nativeAlias, token: key, port: 0, events: { _ in
            AsyncThrowingStream { $0.finish(throwing: LoopError("No local chat models are available.")) }
        }, library: library, boundPort: { signal.yield($0); signal.finish() })
        let listener = Task {
            do { try await bridge.run() } catch { signal.finish(throwing: error) }
            signal.finish()
        }
        libraryListener = listener
        for try await port in ports { return (LocalResponsesClient.endpoint(port: port), key) }
        throw LoopError("The local Codex listener could not start.")
    }

    private func stopLibrary() async {
        let listener = libraryListener
        libraryListener = nil
        listener?.cancel()
        libraryConnection = nil
        await closeUnusedLibrary()
        await listener?.value
    }

    private func closeUnusedLibrary() async {
        guard !libraryActive else { return }
        let entries = library.entries
        library.entries = []
        if native == nil { generation?.cancel() }
        for entry in entries where entry.runtime !== native { await entry.runtime.close() }
    }

    func startInstalledModel(_ model: LocalModel) async {
        guard shutdownTask == nil else { return }
        guard models.contains(where: { $0.id == model.id }), model.isAvailable else {
            notice = ModelPythonExample.folderHelp
            return
        }
        if let example = ModelPythonExample(model) {
            do { try await example.startInTerminal() }
            catch { notice = error.localizedDescription }
        } else if canEditLaunchSettings {
            select(model)
            if selectedID == model.id { start() }
        } else {
            notice = "The model is installed. Stop the current server before starting another one."
        }
    }

    func start() {
        guard canStart else { return }
        let model = selectedModel
        phase = .starting
        notice = nil
        processMonitor = Task {
            do {
                let descriptor = try describe(model)
                let runtime = library.entry(descriptor.alias)?.runtime ?? makeRuntime(model, descriptor: descriptor)
                try Task.checkCancellation()
                native = runtime
                try await startNativeBridge(runtime)
                try Task.checkCancellation()
                phase = .running
            } catch {
                await stopNativeBridge()
                if library.entry(nativeAlias)?.runtime !== native { await native?.close() }
                native = nil
                if !Task.isCancelled { phase = .stopped; notice = error.localizedDescription }
            }
        }
    }

    func stop() async {
        guard phase != .stopping, !integrating, !changingOllama, !restartingChatGPT, pickerInspection == nil else { return }
        phase = .stopping
        toolCheck?.cancel()
        _ = await toolCheck?.result
        processMonitor?.cancel()
        await processMonitor?.value
        generation?.cancel()
        _ = await generation?.result
        if library.entry(nativeAlias)?.runtime !== native { await native?.close() }
        await stopNativeBridge()
        native = nil
        phase = .stopped
    }

    func setCodexConnection(_ enabled: Bool) async {
        guard canChangeConnection else { return }
        guard enabled != linked else { return }
        connectionStage = enabled ? "Preparing connection…" : "Disconnecting from Codex…"
        notice = nil
        defer { connectionStage = nil }
        await changeIntegration(enabled)
    }

    private func changeIntegration(_ enabled: Bool, refreshCompanions: Bool = true, resumingBackground: Bool = false) async {
        guard !integrating, enabled != linked || resumingBackground else { return }
        notice = nil
        integrating = true
        defer { integrating = false }
        do {
            if enabled {
                guard let executable = findCodexExecutable() else {
                    throw LoopError("Install ChatGPT for Mac with Codex support, then try again.")
                }
                connectionStage = "Connecting local models to Codex…"
                let (endpoint, apiKey) = try await startLibrary()
                libraryConnection = (endpoint, apiKey)
                let models = library.descriptors
                let integration = self.integration
                let llama = await discoverLlamaCatalog()
                let preference = defaults.object(forKey: Self.ollamaPreference) as? Bool
                pickerListener = try await Task.detached {
                    let enabled = try preference ?? integration.ollamaStatus(executable: executable).connected
                    if resumingBackground {
                        return try await integration.resumeBackgroundPicker(executable: executable, models: models,
                                                                             runtime: .init(endpoint: endpoint, key: apiKey),
                                                                             includeOllama: enabled, llama: llama)
                    }
                    return try await integration.connect(executable: executable, models: models,
                                                         endpoint: endpoint, apiKey: apiKey, includeOllama: enabled, llama: llama)
                }.value
                await showCompanionRoutes(pickerListener)
                sharedPicker = pickerListener != nil
                llamaCatalog = sharedPicker ? llama : nil
                if let pickerListener { managedOllamaEnabled = !(await pickerListener.routing.routes).ollamaModels.isEmpty }
                linked = integration.hasSettings
            } else {
                try await disconnectCodex(refreshCompanions: refreshCompanions)
            }
        } catch {
            if enabled {
                await stopLibrary()
                linked = integration.hasSettings
            }
            notice = error.localizedDescription
        }
    }

    private func disconnectCodex(refreshCompanions: Bool) async throws {
        let integration = self.integration
        let executable = findCodexExecutable()
        let ownsListener = pickerListener != nil || libraryListener != nil
        let wasBackground = integration.usesBackgroundPicker
        if ownsListener, !integration.hasSettings {
            throw LoopError("The Codex recovery record is missing. Lit Loop will keep the connection running. Open Connection Help to restore your settings from a backup.")
        }
        if integration.hasSettings {
            let anotherCopyIsServing: Bool
            if ownsListener { anotherCopyIsServing = false }
            else if wasBackground { anotherCopyIsServing = integration.backgroundHasOtherModelServer }
            else { anotherCopyIsServing = await integration.hasActiveRecordedConnection() }
            if anotherCopyIsServing {
                linked = false
                sharedPicker = false
                notice = "The Codex connection is already running in another copy of Lit Loop."
                return
            }
            guard let executable else {
                throw LoopError("Lit Loop needs the Codex client to restore your settings. Reinstall ChatGPT for Mac or follow the connection recovery guide.")
            }
            do {
                try await Task.detached { try integration.disable(executable: executable, requireReceipt: ownsListener) }.value
            } catch {
                throw LoopError("Couldn’t restore Codex settings. " + error.localizedDescription)
            }
        }
        // Keep the connection available until the settings write has been verified.
        do {
            if wasBackground { try await integration.stopBackgroundPicker() }
            else { try await pickerListener?.stop() }
        } catch {
            notice = "Codex settings were restored. Couldn’t remove the background router: " + error.localizedDescription
        }
        pickerListener = nil
        await showCompanionRoutes(nil)
        llamaCatalog = nil
        await stopLibrary()
        linked = false
        sharedPicker = false
        newChatProvider = nil
        if refreshCompanions, let executable,
           let status = try? await Task.detached(operation: { try integration.ollamaStatus(executable: executable) }).value {
            externalOllamaEnabled = status.connected
            directOllamaEndpoint = status.connected ? status.endpoint : nil
            ollamaDetected = status.hasConfiguration
            ollamaCatalog = status.pickerCatalog
        }
    }

    func refreshNewChatProvider() async {
        guard linked, let executable = findCodexExecutable() else { newChatProvider = nil; return }
        let integration = self.integration
        let provider = try? await Task.detached { try integration.currentProvider(executable: executable) }.value
        if !Task.isCancelled && linked && connectionStage == nil { newChatProvider = provider }
    }

    func selectNewChatProvider(local: Bool) async {
        guard linked, canChangeConnection, let executable = findCodexExecutable() else { return }
        connectionStage = "Switching provider…"
        integrating = true
        defer { integrating = false; connectionStage = nil }
        do {
            let integration = self.integration
            try await Task.detached { try integration.selectProvider(local: local, executable: executable) }.value
            newChatProvider = local ? CodexIntegration.provider : "openai"
        } catch {
            newChatProvider = nil
            notice = error.localizedDescription
        }
    }

    private var diagnosticRuntime: ModelRuntime? {
        if phase == .running { return native }
        return linked ? library.entry(nativeAlias)?.runtime : nil
    }

    var canDiagnoseSelection: Bool { (selectedModel?.kind.supportsChat ?? true) && diagnosticRuntime != nil }

    func test(_ prompt: String) async throws -> String {
        guard shutdownTask == nil else { throw CancellationError() }
        guard let runtime = diagnosticRuntime else { throw LoopError("Start a model or connect it to Codex first.") }
        guard generation == nil else { throw LoopError("A response is already in progress.") }
        let task = Task { try await runtime.respond(prompt) }
        generation = task
        defer { generation = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func testTools() async throws {
        guard canChangeConnection else { throw LoopError("Wait for the current operation to finish, then try again.") }
        toolCheckStage = "Checking Codex tools…"
        let task = Task { try await performToolCheck() }
        toolCheck = task
        defer { toolCheck = nil; toolCheckStage = nil }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func transcribe(_ file: URL) async throws -> String {
        guard let native, phase == .running else { throw LoopError("Start the transcription model first.") }
        return try await native.transcribe(file)
    }

    private func listen(_ runtime: ModelRuntime, host: String, key: String) async throws -> Task<Void, Never> {
        let bridge = NativeBridge(alias: nativeAlias, token: key, port: port, catalogName: selectionName,
                                  catalogContext: runtime.context, catalogSupportsImages: runtime.supportsImages,
                                  catalogSupportsAudio: prefersSystem && runtime.acceptsAudio,
                                  bindHost: host, transcribe: runtime.acceptsAudio ? runtime.transcribe : nil,
                                  events: runtime.events)
        let (ready, signal) = AsyncThrowingStream<Void, Error>.makeStream()
        let listener = Task {
            var failure = "The model server stopped listening."
            do { try await bridge.run { signal.yield(()); signal.finish() } }
            catch {
                failure = error.localizedDescription
                signal.finish(throwing: error)
            }
            signal.finish()
            guard !Task.isCancelled, self.native === runtime, phase == .running else { return }
            if host == boundExternalIP {
                boundExternalIP = nil
                externalBridge = nil
                notice = failure
            } else if host == "127.0.0.1" || host == "0.0.0.0" {
                bridgeTask = nil
                await stop()
                notice = failure
            }
        }
        do {
            for try await _ in ready {
                try Task.checkCancellation()
                return listener
            }
            throw LoopError("The local model server stopped before it was ready.")
        } catch {
            listener.cancel()
            await listener.value
            throw error
        }
    }

    private func startExternalListener(_ runtime: ModelRuntime, ip: String) async throws {
        let listener = try await listen(runtime, host: ip, key: bridgeKey)
        guard native === runtime, phase == .running || phase == .starting else {
            listener.cancel()
            await listener.value
            throw CancellationError()
        }
        externalBridge = listener
        boundExternalIP = ip
    }

    private func startNativeBridge(_ runtime: ModelRuntime) async throws {
        guard bridgeTask == nil else { return }
        if networkMode == .lan {
            lanIP = await Task.detached { InferenceNetwork.lanAddress }.value
        }
        bridgeKey = UUID().uuidString + UUID().uuidString
        bridgeTask = try await listen(runtime, host: networkMode == .lan ? "0.0.0.0" : "127.0.0.1", key: bridgeKey)
        if networkMode == .tailscale {
            tailscaleIP = await InferenceNetwork.tailscaleAddress()
            if let ip = tailscaleIP {
                do { try await startExternalListener(runtime, ip: ip) }
                catch is CancellationError { throw CancellationError() }
                catch { notice = "The model is available on this Mac. Tailscale could not connect: " + error.localizedDescription }
            }
        }
    }

    private func stopNativeBridge() async {
        bridgeTask?.cancel()
        externalBridge?.cancel()
        await bridgeTask?.value
        await externalBridge?.value
        bridgeTask = nil
        externalBridge = nil
        boundExternalIP = nil
        bridgeKey = ""
    }

    private func performToolCheck() async throws {
        guard let runtime = diagnosticRuntime,
              let connection = phase == .running ? (endpoint: endpoint, key: bridgeKey) : libraryConnection,
              let port = connection.endpoint.port else { throw LoopError("Start a model or connect it to Codex first.") }
        let alias = nativeAlias
        let client = LocalResponsesClient(apiKey: connection.key)
        toolCheckStage = "Checking model responses…"
        try await client.checkResponses(port: port, alias: alias)
        toolCheckStage = "Checking tool calls…"
        try await client.checkToolRoundTrip(port: port, alias: alias)
        guard let executable = findCodexExecutable() else { throw LoopError("Install ChatGPT with Codex to finish the check.") }
        toolCheckStage = "Testing a Codex chat…"
        try await CodexIntegration.verifyChat(executable: executable, alias: alias, context: runtime.context,
                                              endpoint: connection.endpoint, key: connection.key)
    }

    func prepareToQuit() async -> Bool {
        if let shutdownTask { return await shutdownTask.value }
        let task = Task { await finishShutdown() }
        shutdownTask = task
        let ready = await task.value
        if !ready { shutdownTask = nil }
        return ready
    }

    private func finishShutdown() async -> Bool {
        // An in-flight connection or picker refresh can still write settings.
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while connectionOperationInProgress {
            guard ContinuousClock.now < deadline else {
                notice = "Finish the current connection operation, then quit Lit Loop again."
                return false
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        toolCheck?.cancel()
        _ = await toolCheck?.result
        if keepsCodexPickerOnQuit {
            do {
                if let pickerListener {
                    try pickerListener.background?.pause(at: pickerListener.endpoint)
                }
            } catch {
                notice = "Couldn’t pause the Codex connection. " + error.localizedDescription
                return false
            }
            await stopLibrary()
        } else if linked {
            await changeIntegration(false, refreshCompanions: false)
            guard !linked else { return false }
        }
        catalogMonitor?.cancel()
        networkMonitor?.cancel()
        cancelDownload()
        await catalogMonitor?.value
        await networkMonitor?.value
        await downloadTask?.value
        await disconnectClaude()
        await stop()
        while phase == .stopping { try? await Task.sleep(for: .milliseconds(50)) }
        return true
    }

    private func saveModels() {
        if libraryActive { syncLibrary() }
        defaults.set(try? JSONEncoder().encode(models), forKey: "models")
        defaults.set(selectedID?.uuidString, forKey: "selectedModel")
    }

    nonisolated static func codexExecutable() -> URL? {
        var candidates: [String] = []
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: CodexIntegration.bundleIdentifier) {
            let resources = app.appending(path: "Contents/Resources")
            candidates += [
                resources.appending(path: "codex-cli/CodexCLI.app/Contents/MacOS/codex").path,
                resources.appending(path: "codex").path
            ]
        }
        candidates += ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        return LoopPaths.executable(in: candidates)
    }
}

extension LoopState {
    enum PickerChange {
        case connection(Bool)
        case ollama(Bool)
        case llama(Bool)
        case defaultProvider(local: Bool)
        case stopModel
    }

    /// Keep consent ahead of any settings write. Only a successful change can restart the app.
    func requestPickerChange(_ change: PickerChange) async {
        let target = NSRunningApplication.runningApplications(withBundleIdentifier: CodexIntegration.bundleIdentifier).first
        let bundleURL = target?.bundleURL ?? chatGPTURL
        await requestPickerChange(change, confirm: { action in
            target == nil || ChatGPTRestart.confirm(action)
        }, restart: {
            if let target {
                guard let bundleURL else { throw LoopError("Settings were saved. Open ChatGPT from Applications.") }
                try await ChatGPTRestart.restart(target, at: bundleURL)
            }
        })
    }

    func requestPickerChange(_ change: PickerChange, confirm: (String) -> Bool,
                             restart: () async throws -> Void) async {
        guard canChangeConnection else { return }
        let action: String
        switch change {
        case let .ollama(enabled):
            guard managesCompanionModels, ollamaDetected, enabled != ollamaEnabled else { return }
            action = enabled ? "add Ollama models" : "remove Ollama models"
            pendingOllamaSelection = enabled
        case let .llama(enabled):
            guard managesCompanionModels, enabled != llamaEnabled else { return }
            action = enabled ? "add llama.cpp models" : "remove llama.cpp models"
            pendingLlamaSelection = enabled
        case let .connection(enabled):
            guard enabled != linked else { return }
            action = enabled ? "add local models" : "remove local models"
        case .defaultProvider(let local):
            guard linked, newChatProvider != (local ? CodexIntegration.provider : "openai") else { return }
            action = "change the default provider"
        case .stopModel:
            await stop()
            return
        }
        defer {
            pendingOllamaSelection = nil
            pendingLlamaSelection = nil
        }
        restartingChatGPT = true
        let accepted = confirm(action)
        restartingChatGPT = false
        guard accepted, shutdownTask == nil else { return }

        switch change {
        case .ollama(let enabled):
            guard await setManagedOllama(enabled) else { notice = ollamaMessage; return }
        case .llama(let enabled):
            guard await setManagedLlama(enabled) else { return }
        case let .connection(enabled):
            await setCodexConnection(enabled)
            guard notice == nil, linked == enabled else { return }
        case .defaultProvider(let local):
            await selectNewChatProvider(local: local)
            guard newChatProvider == (local ? CodexIntegration.provider : "openai") else { return }
        case .stopModel: return
        }
        guard shutdownTask == nil else { return }
        restartingChatGPT = true
        defer { restartingChatGPT = false }
        do { try await restart() }
        catch { notice = error.localizedDescription; ollamaMessage = notice }
    }
}

@MainActor
enum ChatGPTRestart {
    private static let warning = "Any running task will stop."

    static func alert(for action: String) -> NSAlert {
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        alert.messageText = "Restart ChatGPT to " + action + "?"
        alert.informativeText = "ChatGPT must restart to " + action + ". " + warning
        alert.addButton(withTitle: "Restart ChatGPT")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        // Let AppKit size and style the panel before emphasizing the warning in its body.
        alert.layout()
        if let body = alert.window.contentView?.subviews.compactMap({ $0 as? NSTextField })
            .first(where: { $0.stringValue == alert.informativeText }), let font = body.font {
            let message = NSMutableAttributedString(attributedString: body.attributedStringValue)
            let range = (message.string as NSString).range(of: warning, options: .backwards)
            message.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask), range: range)
            body.attributedStringValue = message
        }
        return alert
    }

    static func confirm(_ action: String) -> Bool {
        NSApp.activate()
        return alert(for: action).runModal() == .alertFirstButtonReturn
    }

    static func restart(_ original: NSRunningApplication, at bundleURL: URL) async throws {
        // Launch Services can mark an app terminated before its process has released
        // its single-instance lock. Wait for the original PID to actually exit.
        let oldPID = original.processIdentifier
        func originalIsRunning() -> Bool {
            oldPID > 0 && (kill(oldPID, 0) == 0 || errno == EPERM)
        }
        if originalIsRunning() {
            if !original.isTerminated && !original.terminate() && originalIsRunning() {
                throw LoopError("ChatGPT declined to quit. Your settings were saved.")
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while originalIsRunning() {
                guard ContinuousClock.now < deadline else { throw LoopError("ChatGPT is still quitting. Reopen it when it finishes.") }
                try await Task.sleep(for: .milliseconds(150))
            }
        }

        let windowURL = URL(string: "codex://threads/new?mode=codex")!
        for attempt in 1...3 {
            // Target the same installation. A manual or automatic relaunch during
            // the settings change may already have provided a replacement process.
            let replacement = NSWorkspace.shared.runningApplications.first {
                !$0.isTerminated && $0.processIdentifier != oldPID && $0.bundleURL?.standardizedFileURL == bundleURL.standardizedFileURL
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = replacement == nil
            configuration.allowsRunningApplicationSubstitution = false
            do {
                let opened = try await NSWorkspace.shared.open([windowURL], withApplicationAt: bundleURL, configuration: configuration)
                // Electron can briefly launch and exit during a relaunch. Allow
                // that handoff to settle before reporting a successful restart.
                try await Task.sleep(for: .seconds(1))
                if opened.processIdentifier > 0, opened.processIdentifier != oldPID, !opened.isTerminated,
                   kill(opened.processIdentifier, 0) == 0 { return }
            } catch is CancellationError { throw CancellationError() }
            catch {
                if attempt == 3 { throw LoopError("ChatGPT quit, but macOS could not reopen it. " + error.localizedDescription) }
            }
            if attempt < 3 { try await Task.sleep(for: .milliseconds(500 * attempt)) }
        }
        throw LoopError("ChatGPT exited again while reopening. Your settings were saved. Open ChatGPT from Applications.")
    }
}
