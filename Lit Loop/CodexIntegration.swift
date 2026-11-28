import Darwin
import Foundation

struct CodexIntegration: Sendable {
    static let provider = "lit-local-loop"
    static let bundleIdentifier = "com.openai.codex"
    static let displayName = "ChatGPT"
    static let integrationDescription = "Use available local models on demand in Codex."
    private static let providerPath = "model_providers." + provider
    private let support: URL
    private let codexHome: URL?
    private let ollamaHome: URL
    private let backgroundPicker: BackgroundPicker?
    private var receipt: URL { support.appending(path: "codex-restore.json") }
    static let catalogFilename = "codex-models.json"
    static func catalogURL(for endpoint: URL) -> URL {
        endpoint.deletingLastPathComponent().appending(path: catalogFilename)
    }

    init(support: URL = LoopPaths.support, codexHome: URL? = nil, ollamaHome: URL? = nil,
         backgroundPickerService: BackgroundPicker.Service? = nil) {
        self.support = support
        self.codexHome = codexHome
        self.ollamaHome = ollamaHome ?? (codexHome ?? FileManager.default.homeDirectoryForCurrentUser).appending(path: ".ollama")
        self.backgroundPicker = backgroundPickerService.map { .init(support: support, service: $0) }
    }

    var hasSettings: Bool { FileManager.default.fileExists(atPath: receipt.path) }

    var recordedAlias: String? { try? readReceipt().alias }

    func enable(executable: URL, alias: String, endpoint: URL, apiKey: String, expectedIDs: Set<String>? = nil) throws {
        guard !hasSettings else { throw LoopError("Turn off the existing Codex connection first.") }
        let rpc = try CodexRPC(executable: executable, home: codexHome)
        defer { rpc.close() }
        let config = try rpc.userConfig()
        guard config.value(at: Self.providerPath) is NSNull else {
            throw LoopError("A Codex provider named lit-local-loop already exists.")
        }
        let applied: [String: Any] = [
            Self.providerPath: [
                "name": "Lit Loop",
                "base_url": endpoint.absoluteString,
                "wire_api": "responses",
                "model_catalog_url": Self.catalogURL(for: endpoint).absoluteString,
                "requires_openai_auth": false,
                "experimental_bearer_token": apiKey
            ]
        ]
        let original = Dictionary(uniqueKeysWithValues: [Self.providerPath, "model_provider", "model"].map { ($0, config.value(at: $0)) })

        try FileManager.default.createDirectory(
            at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try Self.writeJSON(["version": 1, "alias": alias, "configPath": Self.configPath(config), "original": original, "applied": applied], to: receipt)
        do {
            try rpc.write(applied, using: config)
            let probe = try CodexRPC(executable: executable, home: codexHome)
            defer { probe.close() }
            guard try (expectedIDs ?? [alias]).isSubset(of: probe.modelIDs(provider: Self.provider)) else {
                throw LoopError("Codex could not discover the local model in the Lit Loop provider.")
            }
        } catch {
            rpc.close()
            try? disable(executable: executable)
            throw error
        }
    }

    var usesSharedPicker: Bool {
        (try? readReceipt().applied["openai_base_url"] as? String) != nil
    }

    var usesBackgroundPicker: Bool { (try? readReceipt().background) == true }
    var backgroundHasOtherModelServer: Bool { backgroundPicker?.hasOtherModelServer == true }

    func stopBackgroundPicker() async throws {
        try await backgroundPicker?.stop()
    }

    private var sharedCatalog: URL { support.appending(path: "shared-picker-models.json") }

    struct OllamaConfiguration {
        let endpoint: URL
        let catalog: URL
    }

    private func upstreamValue(_ key: String, config: CodexRPC.UserConfig) throws -> Any {
        let effective = config.effectiveValue(at: key)
        guard hasSettings else { return effective }
        let journal = try readReceipt(for: config)
        guard let applied = journal.applied[key], (applied as? NSObject)?.isEqual(effective) == true else { return effective }
        return journal.upstream[key] ?? journal.original[key] ?? NSNull()
    }

    private static func ollamaEndpoint(_ value: Any) -> URL? {
        guard let base = value as? String, let url = URL(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme), let host = url.host?.lowercased(),
              url.query == nil, url.fragment == nil, url.user == nil, url.password == nil else { return nil }
        var ip = in_addr(), ip6 = in6_addr()
        let ipv4Loopback = inet_pton(AF_INET, host, &ip) == 1 && UInt32(bigEndian: ip.s_addr) >> 24 == 127
        let ipv6Loopback = inet_pton(AF_INET6, host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), &ip6) == 1
            && withUnsafeBytes(of: &ip6) { $0.dropLast().allSatisfy { $0 == 0 } && $0.last == 1 }
        guard host == "localhost" || ipv4Loopback || ipv6Loopback else { return nil }
        let path = url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path
        guard path.hasSuffix("/api/codex/v1") else { return nil }
        return url.absoluteString.hasSuffix("/") ? URL(string: String(url.absoluteString.dropLast())) : url
    }

    private static func configuredOllamaServer() -> URL? {
        let host = ProcessInfo.processInfo.environment["OLLAMA_HOST"] ?? "http://127.0.0.1:11434"
        let base = host.contains("://") ? host : "http://" + host
        guard let server = URL(string: base),
              ollamaEndpoint(server.appending(path: "api/codex/v1").absoluteString) != nil else { return nil }
        return server
    }

    func ollamaContextReport(endpoint: URL?, sharedModels: Set<String>?, externalCatalog: URL?) async -> OllamaContextReport {
        let catalogURL = sharedModels != nil ? sharedCatalog : externalCatalog
        let saved = Set(savedOllamaModels ?? [])
        let rows = catalogURL.flatMap { try? Self.catalog(at: $0) } ?? []
        let picker = rows.compactMap { row -> OllamaContextReport.PickerModel? in
            guard let name = row["slug"] as? String else { return nil }
            let belongsToOllama = sharedModels?.contains(name) ?? (saved.contains(name) || row["description"] as? String == "Ollama model")
            guard belongsToOllama else { return nil }
            return .init(name: name, context: row["context_window"] as? Int)
        }
        let server: URL?
        if let endpoint {
            // Both picker endpoints were validated as local when the route was configured.
            let suffix = endpoint.path.hasSuffix("/api/codex/v1") ? "/api/codex/v1" : "/v1"
            var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
            components?.path = String(endpoint.path.dropLast(suffix.count))
            server = components?.url
        } else {
            server = Self.configuredOllamaServer()
        }
        return await OllamaContextReport.fetch(server: server, picker: picker)
    }

    private func ollamaConfiguration(_ config: CodexRPC.UserConfig) throws -> OllamaConfiguration? {
        guard let url = Self.ollamaEndpoint(try upstreamValue("openai_base_url", config: config)),
              let path = try upstreamValue("model_catalog_json", config: config) as? String,
              path.hasPrefix("/"), path != sharedCatalog.path,
              let catalog = try? Self.catalog(at: URL(fileURLWithPath: path)), !catalog.isEmpty else { return nil }
        return .init(endpoint: url, catalog: URL(fileURLWithPath: path))
    }

    struct OllamaStatus: Sendable {
        let connected: Bool
        let hasConfiguration: Bool
        let pickerCatalog: URL?
        let endpoint: URL?
    }

    private var savedOllamaModels: [String]? {
        guard let data = try? Data(contentsOf: ollamaHome.appending(path: "config.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let integrations = json["integrations"] as? [String: Any],
              let chatGPT = integrations["chatgpt"] as? [String: Any] else { return nil }
        return chatGPT["models"] as? [String] ?? []
    }

    func ollamaStatus(executable: URL) throws -> OllamaStatus {
        let rpc = try CodexRPC(executable: executable, home: codexHome)
        defer { rpc.close() }
        let config = try rpc.userConfig()
        let expected = URL(fileURLWithPath: config.path).deletingLastPathComponent().appending(path: "ollama-launch-models.json")
        // Ollama's menu checks the user config on disk, even if the server is
        // stopped or the catalog is damaged. Our receipt describes routing only.
        let provider = config.value(at: "model_provider") as? String
        let catalogPath = config.value(at: "model_catalog_json") as? String
        let isManagedCatalog = catalogPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == expected.resolvingSymlinksInPath().path
        let current = (provider == nil || provider == "openai")
            && Self.ollamaEndpoint(config.value(at: "openai_base_url")) != nil
            && isManagedCatalog
        let upstream = try ollamaConfiguration(config)
        return OllamaStatus(connected: current, hasConfiguration: current || upstream != nil || savedOllamaModels != nil,
                            pickerCatalog: upstream?.catalog, endpoint: upstream?.endpoint)
    }

    func watchedFiles(executable: URL, ollamaCatalog: URL?) -> [URL] {
        let home = codexHome ?? ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex")
        var files = ["config.toml", "models_cache.codex_work_desktop.json", "models_cache.json",
                     "ollama-launch-models.json", "ollama-launch-codex-routing.json"].map { home.appending(path: $0) }
        if let catalog = ollamaCatalog {
            files += [catalog, catalog.deletingLastPathComponent().appending(path: "ollama-launch-codex-routing.json")]
        }
        return files + [executable, ollamaHome.appending(path: "config.json")]
    }

    var recordedListenerIsRunning: Bool {
        guard let record = try? readReceipt() else { return false }
        let provider = record.applied[Self.providerPath] as? [String: Any]
        guard let base = (record.applied["openai_base_url"] ?? provider?["base_url"]) as? String,
              let endpoint = URL(string: base), endpoint.host == "127.0.0.1",
              let port = endpoint.port, (1...65535).contains(port) else { return false }
        return (try? LoopbackPort.check(port)) == nil
    }

    func hasActiveRecordedConnection() async -> Bool {
        guard recordedListenerIsRunning else { return false }
        // Older provider receipts only identify a port. Leave those to the running copy.
        guard let base = (try? readReceipt())?.applied["openai_base_url"] as? String,
              let endpoint = URL(string: base), let port = endpoint.port else { return true }
        let components = endpoint.pathComponents
        guard components.count == 3, components[2] == "v1",
              let token = UUID(uuidString: components[1]),
              base == "http://127.0.0.1:\(port)/\(token.uuidString.lowercased())/v1" else { return true }
        return await Self.isPickerEndpointActive(endpoint)
    }

    static func isPickerEndpointActive(_ endpoint: URL) async -> Bool {
        // The shared listener returns 426 for GET /responses on its private path without forwarding.
        // An unrelated process may have reused the old port after Lit Loop exited.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 2
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: endpoint.appending(path: "responses"), timeoutInterval: 2)
        do {
            let (_, response) = try await session.data(for: request, delegate: LoopbackProbe())
            return (response as? HTTPURLResponse)?.statusCode == 426
        } catch {
            return false
        }
    }

    private final class LoopbackProbe: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let nativeCatalogNames = ["models_cache.codex_work_desktop.json", "models_cache.json"]

    private func nativeCatalogFile(_ config: CodexRPC.UserConfig) -> URL? {
        let home = URL(fileURLWithPath: config.path).deletingLastPathComponent()
        return Self.nativeCatalogNames.map { home.appending(path: $0) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func catalog(at file: URL, client: URL? = nil) throws -> [[String: Any]] {
        guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
              let rows = object["models"] as? [[String: Any]], !rows.isEmpty,
              rows.allSatisfy({ $0["slug"] as? String != nil }) else { throw LoopError("Invalid model catalog at " + file.path) }
        if let client, let cacheVersion = object["client_version"] as? String {
            let output = try RuntimeCommand.capture(client, ["--version"])
            // Codex cache versions omit prerelease suffixes such as "-alpha.13".
            if let line = output.split(separator: "\n").first(where: { $0.hasPrefix("codex-cli ") }),
               let version = line.split(separator: " ").last?.split(separator: "-").first,
               version != cacheVersion.split(separator: "-").first {
                throw LoopError("Codex was updated. Reopen Codex to refresh its OpenAI catalog, then reconnect the local model.")
            }
        }
        return rows.sorted { ($0["priority"] as? Int ?? 0) < ($1["priority"] as? Int ?? 0) }
    }

    private struct Picker {
        let data: Data
        let routes: SharedPickerRouter.Routes
        let first: String
        let localIDs: [String]
    }

    private func picker(rpc: CodexRPC, config: CodexRPC.UserConfig, models: [LocalModelDescriptor], includeOllama: Bool, llama: LlamaServerCatalog?) async throws -> Picker {
        let detected = try ollamaConfiguration(config)
        let originalCatalog = try upstreamValue("model_catalog_json", config: config)
        let originalBase = try upstreamValue("openai_base_url", config: config)
        let nativeConfiguration = originalBase is NSNull && originalCatalog is NSNull
        let savedOllamaRoute = usesSharedPicker && Self.ollamaEndpoint(originalBase) != nil
        guard try rpc.providerSelection().id == "openai", detected != nil || nativeConfiguration || savedOllamaRoute else {
            throw LoopError("The active Codex provider or custom endpoint has its own routing. Its settings were preserved.")
        }
        guard let nativeFile = nativeCatalogFile(config) else {
            throw LoopError("Open a GPT chat in Codex to load its model catalog, then reconnect.")
        }
        var cloud = try Self.catalog(at: nativeFile, client: rpc.executable)
        var ids = Set<String>()
        cloud = cloud.filter { ids.insert($0["slug"] as! String).inserted }
        let localIDs = models.map(\.alias)
        let localSet = Set(localIDs)
        guard localSet.count == models.count, ids.isDisjoint(with: localSet), let firstVisible = cloud.firstIndex(where: { $0["visibility"] as? String == "list" }) else {
            throw LoopError("Codex needs a visible OpenAI model and a distinct local model ID.")
        }
        let preferred = config.effectiveValue(at: "model") as? String
        let defaultIndex = cloud.firstIndex { $0["slug"] as? String == preferred && $0["visibility"] as? String == "list" } ?? firstVisible
        let first = cloud.remove(at: defaultIndex)
        cloud.insert(first, at: 0)
        let openAIIDs = ids
        var entries = cloud + models.map { model in
            var row = model.catalogEntry
            let appleModel = model.alias == NativeModel.onDeviceAlias || model.alias == NativeModel.privateCloudComputeAlias
            let owner = appleModel ? "macOS" : "Lit Loop"
            row["display_name"] = model.name + " · " + owner
            return row
        }
        var ollamaIDs = Set<String>()
        var ollamaURL = detected?.endpoint
        if includeOllama, let detected {
            // Ollama's launch catalog includes copies of GPT metadata. Its routing
            // manifest identifies Ollama entries even when a GPT entry has retired.
            let manifest = detected.catalog.deletingLastPathComponent().appending(path: "ollama-launch-codex-routing.json")
            var routed: Set<String>?
            if FileManager.default.fileExists(atPath: manifest.path) {
                let json = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
                guard let rows = json?["models"] as? [[String: Any]] else { throw LoopError("Invalid Ollama routing configuration.") }
                routed = Set(rows.compactMap { $0["slug"] as? String })
            }
            for row in try Self.catalog(at: detected.catalog) {
                let id = row["slug"] as! String
                if localSet.contains(id) { throw LoopError("The local model ID already exists in the Ollama catalog.") }
                guard !openAIIDs.contains(id), routed?.contains(id) ?? (row["description"] as? String == "Ollama model"),
                      ollamaIDs.insert(id).inserted else { continue }
                var labeled = row
                labeled["display_name"] = (row["display_name"] as? String ?? id) + " · Ollama"
                entries.append(labeled)
            }
        }
        if includeOllama, detected == nil, let models = savedOllamaModels, !models.isEmpty {
            // Ollama removes its launch catalog on disconnect. Its saved ChatGPT
            // selection can still run through its local Responses API.
            guard let server = Self.configuredOllamaServer() else {
                throw LoopError("Configure a local Ollama host to include its models.")
            }
            ollamaURL = server.appending(path: "v1")
            let metadata = await OllamaContextReport.fetch(server: server, picker: models.map {
                .init(name: $0, context: nil)
            }, includeRunningOnlyModels: false)
            for id in models where !id.isEmpty && !openAIIDs.contains(id) && ollamaIDs.insert(id).inserted {
                guard !localSet.contains(id) else { throw LoopError("The local model ID already exists in Ollama.") }
                let info = metadata.rows.first { $0.name == id }
                var row = Self.modelEntry(alias: id, name: id, context: info?.codexContext ?? 4096,
                                          supportsImages: false, supportsAudio: false)
                // Ollama's launcher advertises Codex tool search on tool-capable models.
                row["supports_search_tool"] = info?.supportsTools == true
                row["display_name"] = id + " · Ollama"
                row["description"] = "Ollama model"
                entries.append(row)
            }
        }
        let reserved = openAIIDs.union(localSet).union(ollamaIDs)
        for model in llama?.models ?? [] {
            guard !reserved.contains(model.alias) else { throw LoopError("A llama.cpp model ID conflicts with another Codex model.") }
            var row = model.catalogEntry
            row["display_name"] = model.name + " · Llama App"
            entries.append(row)
        }
        for index in entries.indices { entries[index]["priority"] = index }
        // A stopped Ollama listener must not interrupt an OpenAI chat.
        let cloudURL = try rpc.nativeOpenAIEndpoint(config: config)
        return try Picker(data: JSONSerialization.data(withJSONObject: ["models": entries], options: [.sortedKeys]),
                          routes: .init(openAI: cloudURL, openAIModels: openAIIDs, ollama: ollamaURL, ollamaModels: ollamaIDs, localModels: localSet, llama: llama),
                          first: first["slug"] as! String, localIDs: localIDs)
    }

    private func verify(_ picker: Picker, executable: URL, endpoint: URL) throws {
        let probe = try CodexRPC(executable: executable, home: codexHome)
        defer { probe.close() }
        let config = try probe.userConfig()
        let ids = try probe.modelIDs()
        let llamaIDs = Set(picker.routes.llama?.models.map(\.alias) ?? [])
        let companionIDs = picker.routes.ollamaModels.union(llamaIDs)
        let local = ids.prefix(while: picker.routes.openAIModels.contains).endIndex
        guard config.effectiveValue(at: "openai_base_url") as? String == endpoint.absoluteString,
              config.effectiveValue(at: "model_catalog_json") as? String == sharedCatalog.path,
              ids.first == picker.first,
              Array(ids.dropFirst(local).prefix(picker.localIDs.count)) == picker.localIDs,
              ids.dropFirst(local + picker.localIDs.count).allSatisfy(companionIDs.contains),
              llamaIDs.isSubset(of: ids) else {
            throw LoopError("This version of Codex could not load the shared picker in the requested order.")
        }
    }

    func connect(executable: URL, models: [LocalModelDescriptor], endpoint: URL,
                 apiKey: String, includeOllama: Bool = false, llama: LlamaServerCatalog? = nil) async throws -> CodexPickerConnection? {
        guard !hasSettings else { throw LoopError("Turn off the existing Codex connection first.") }
        let rpc = try CodexRPC(executable: executable, home: codexHome)
        defer { rpc.close() }
        let config = try rpc.userConfig()
        guard let alias = models.first?.alias else { throw LoopError("No local chat models are available.") }
        if nativeCatalogFile(config) == nil, config.effectiveValue(at: "model_catalog_json") is NSNull {
            // Existing standalone provider remains available to offline / unsigned users.
            try enable(executable: executable, alias: alias, endpoint: endpoint, apiKey: apiKey, expectedIDs: Set(models.map(\.alias)))
            return nil
        }
        let picker = try await picker(rpc: rpc, config: config, models: models, includeOllama: includeOllama, llama: llama)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try picker.data.write(to: sharedCatalog, options: .atomic)
        let listener: CodexPickerConnection
        if let backgroundPicker {
            listener = try await backgroundPicker.start(routes: picker.routes, runtime: .init(endpoint: endpoint, key: apiKey))
        } else {
            listener = CodexPickerConnection(try await SharedPickerRouter(runtime: endpoint, runtimeKey: apiKey, routes: picker.routes).start())
        }
        let applied: [String: Any] = ["model_catalog_json": sharedCatalog.path, "openai_base_url": listener.endpoint.absoluteString]
        let original = Dictionary(uniqueKeysWithValues: applied.keys.map { ($0, config.value(at: $0)) })
        let upstream = Dictionary(uniqueKeysWithValues: applied.keys.map { ($0, config.effectiveValue(at: $0)) })
        do {
            try Self.writeJSON(["version": 2, "alias": alias, "configPath": Self.configPath(config),
                                "original": original, "applied": applied, "upstream": upstream,
                                "background": listener.background != nil], to: receipt)
            try rpc.write(applied, using: config)
            try verify(picker, executable: executable, endpoint: listener.endpoint)
            return listener
        } catch {
            if hasSettings {
                do { try disable(executable: executable) }
                catch {
                    try? listener.background?.pause(at: listener.endpoint)
                    throw error
                }
            }
            try? await listener.stop()
            throw error
        }
    }

    func resumeBackgroundPicker(executable: URL, models: [LocalModelDescriptor], runtime: SharedPickerRouter.Runtime,
                                includeOllama: Bool, llama: LlamaServerCatalog?) async throws -> CodexPickerConnection {
        guard let backgroundPicker else { throw LoopError("The background Codex picker is unavailable.") }
        let rpc = try CodexRPC(executable: executable, home: codexHome)
        defer { rpc.close() }
        let config = try rpc.userConfig()
        let journal = try readReceipt(for: config)
        guard journal.background, let base = journal.applied["openai_base_url"] as? String,
              let endpoint = URL(string: base) else { throw LoopError("The background Codex connection is missing.") }
        guard config.effectiveValue(at: "model_catalog_json") as? String == sharedCatalog.path,
              config.effectiveValue(at: "openai_base_url") as? String == endpoint.absoluteString else {
            throw LoopError("Codex routing changed outside Lit Loop.")
        }
        let listener = try await backgroundPicker.resume(at: endpoint)
        try backgroundPicker.attach(runtime, at: endpoint)
        do {
            _ = try await refreshPicker(executable: executable, models: models, includeOllama: includeOllama, llama: llama, listener: listener)
        } catch {
            try? backgroundPicker.pause(at: endpoint)
            throw error
        }
        return listener
    }

    func refreshPicker(executable: URL, models: [LocalModelDescriptor], includeOllama: Bool,
                       llama: LlamaServerCatalog? = nil, listener: CodexPickerConnection, requireOllamaModels: Bool = false) async throws -> Bool {
        let rpc = try CodexRPC(executable: executable, home: codexHome)
        defer { rpc.close() }
        let config = try rpc.userConfig()
        guard config.effectiveValue(at: "model_catalog_json") as? String == sharedCatalog.path,
              config.effectiveValue(at: "openai_base_url") as? String == listener.endpoint.absoluteString else {
            throw LoopError("Codex routing changed outside Lit Loop.")
        }
        let picker = try await picker(rpc: rpc, config: config, models: models, includeOllama: includeOllama, llama: llama)
        if requireOllamaModels && picker.routes.ollamaModels.isEmpty {
            throw LoopError("Choose models in Ollama’s ChatGPT settings first.")
        }
        let previous = try Data(contentsOf: sharedCatalog)
        let oldRoutes = await listener.routing.routes
        let changed = previous != picker.data || oldRoutes != picker.routes
        do {
            if changed {
                try picker.data.write(to: sharedCatalog, options: .atomic)
                try await listener.replaceRoutes(picker.routes)
            }
            try verify(picker, executable: executable, endpoint: listener.endpoint)
        }
        catch {
            if changed {
                try previous.write(to: sharedCatalog, options: .atomic)
                try await listener.replaceRoutes(oldRoutes)
            }
            throw error
        }
        return changed
    }

    func currentProvider(executable: URL) throws -> String {
        let rpc = try CodexRPC(executable: executable, home: codexHome)
        defer { rpc.close() }
        return try rpc.providerSelection().id
    }

    func selectProvider(local: Bool, executable: URL) throws {
        let rpc = try CodexRPC(executable: executable, home: codexHome)
        defer { rpc.close() }
        let config = try rpc.userConfig()
        let selection = try rpc.providerSelection()
        let providerID = local ? Self.provider : "openai"
        let journal = try readReceipt(for: config)
        guard let recorded = journal.alias, journal.applied["model_provider"] == nil,
              let entry = journal.applied[Self.providerPath] as? NSDictionary,
              entry.isEqual(config.value(at: Self.providerPath)) else {
            throw LoopError("Turn Use in Codex off and back on to reconnect this model.")
        }
        var alias = recorded
        if local {
            let available = try rpc.modelIDs(provider: Self.provider)
            guard let first = available.first else { throw LoopError("No local chat models are available.") }
            if !available.contains(alias) { alias = first }
        }
        if selection.id == providerID, !local || config.value(at: "model") as? String == alias { return }
        guard selection.canChange else { throw LoopError("Your Codex settings lock the provider for new chats.") }

        var original = journal.original
        var model: Any = NSNull()
        if local {
            if selection.id != Self.provider {
                original["model_provider"] = config.value(at: "model_provider")
                original["model"] = config.value(at: "model")
            }
            if selection.id != Self.provider || alias != recorded {
                try Self.writeJSON(["version": journal.version, "alias": alias, "configPath": Self.configPath(config), "original": original, "applied": journal.applied], to: receipt)
            }
            model = alias
        } else if (original["model_provider"] as? String ?? "openai") == "openai" {
            model = original["model"] ?? NSNull()
        }
        // Switch provider and model in the same version-checked Codex config edit.
        let providerValue: Any = !local && original["model_provider"] is NSNull ? NSNull() as Any : providerID
        try rpc.write(["model_provider": providerValue, "model": model], using: config)
        guard try currentProvider(executable: executable) == providerID else {
            throw LoopError("A higher-priority Codex setting overrides the provider for new chats.")
        }
    }

    func disable(executable: URL, requireReceipt: Bool = false) throws {
        guard hasSettings else {
            if requireReceipt { throw LoopError("The Codex recovery record is missing. Open Connection Help to restore your settings.") }
            return
        }
        let rpc = try CodexRPC(executable: executable, home: codexHome)
        defer { rpc.close() }
        for attempt in 0..<3 {
            let config = try rpc.userConfig()
            let journal = try readReceipt(for: config)
            var restore: [String: Any] = [:]
            for (key, installed) in journal.applied {
                if (installed as? NSObject)?.isEqual(config.value(at: key)) == true {
                    restore[key] = journal.original[key] ?? NSNull()
                }
            }
            // The user may have selected this provider in ChatGPT after enabling it.
            if journal.applied[Self.providerPath] != nil, journal.applied["model_provider"] == nil,
               config.value(at: "model_provider") as? String == Self.provider {
                restore["model_provider"] = journal.original["model_provider"] ?? NSNull()
                if let alias = journal.alias, config.value(at: "model") as? String == alias {
                    restore["model"] = journal.original["model"] ?? NSNull()
                }
            }
            if !restore.isEmpty {
                do {
                    try rpc.write(restore, using: config)
                } catch is CodexRPC.ConfigVersionConflict where attempt < 2 {
                    // Recompute ownership from the latest user layer before retrying.
                    continue
                }
                let verified = try rpc.userConfig()
                guard restore.allSatisfy({ ($0.value as? NSObject)?.isEqual(verified.value(at: $0.key)) == true }) else {
                    throw LoopError("Codex did not confirm the restored settings. The recovery record was retained.")
                }
            }
            try FileManager.default.removeItem(at: receipt)
            return
        }
    }

    // Exercise the installed Codex client using only per-invocation settings.
    static func verifyChat(executable: URL, alias: String, context: Int, endpoint: URL, key: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "local-loop-check-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let code = "loop-" + UUID().uuidString.lowercased()
        try code.write(to: root.appending(path: "verification.txt"), atomically: true, encoding: .utf8)
        let result = root.appending(path: "answer.txt")
        let logURL = root.appending(path: "check.log")
        let log = try LoopPaths.openLog(logURL)
        defer { try? log.close() }
        let codexHome = root.appending(path: "codex", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let catalog = codexHome.appending(path: catalogFilename)
        try writeCatalog(alias: alias, name: alias, context: context, to: catalog)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let catalogPath = String(decoding: try encoder.encode(catalog.path), as: UTF8.self)
        let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                           "HOME": NSHomeDirectory(), "CODEX_HOME": codexHome.path,
                           "LIT_LOOP_CHECK_TOKEN": key]
        let arguments = ["exec", "--ephemeral", "--ignore-user-config", "--skip-git-repo-check",
                         "--sandbox", "read-only", "-C", root.path, "-m", alias,
                         "-c", "model_catalog_json=" + catalogPath,
                         "-c", "model_provider=\"loopcheck\"",
                         "-c", "model_providers.loopcheck={name=\"Local check\",base_url=\"\(endpoint.absoluteString)\",model_catalog_url=\"\(catalogURL(for: endpoint).absoluteString)\",wire_api=\"responses\",env_key=\"LIT_LOOP_CHECK_TOKEN\"}",
                         "-o", result.path, "Use the shell tool to read verification.txt in the working directory. Reply with its contents."]
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = root
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = log
        process.standardError = log
        try Task.checkCancellation()
        try process.run()
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while process.isRunning {
            guard ContinuousClock.now < deadline else {
                throw LoopError("Codex did not finish its read-only tool check within 90 seconds.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard process.terminationStatus == 0, (try? String(contentsOf: result, encoding: .utf8))?.contains(code) == true else {
            let lines = (try? String(contentsOf: logURL, encoding: .utf8))?.components(separatedBy: .newlines) ?? []
            let reason = lines.last { $0.lowercased().hasPrefix("error") }?
                .replacingOccurrences(of: key, with: "[redacted]")
            let detail = reason.map { " " + String($0.prefix(300)) } ?? ""
            throw LoopError("Codex could not complete its read-only tool check with this model." + detail)
        }
    }

    private static func configPath(_ config: CodexRPC.UserConfig) -> String {
        URL(fileURLWithPath: config.path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func readReceipt(for config: CodexRPC.UserConfig? = nil) throws -> (original: [String: Any], applied: [String: Any], alias: String?, version: Int, upstream: [String: Any], background: Bool) {
        let data = try Data(contentsOf: receipt)
        guard let journal = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let original = journal["original"] as? [String: Any],
              let applied = journal["applied"] as? [String: Any] else {
            throw LoopError("The saved Codex settings could not be read.")
        }
        if let config, let path = journal["configPath"] as? String, path != Self.configPath(config) {
            throw LoopError("This recovery record belongs to another Codex config file. Reopen the original Codex home to disconnect.")
        }
        let version = journal["version"] as? Int ?? 0
        guard (0...2).contains(version) else { throw LoopError("Update Lit Loop to read this recovery record.") }
        return (original, applied, journal["alias"] as? String ?? applied["model"] as? String,
                version, journal["upstream"] as? [String: Any] ?? [:], journal["background"] as? Bool == true)
    }

    static func modelCatalog(alias: String, name: String, context: Int, supportsImages: Bool = false, supportsAudio: Bool = false) -> [String: Any] {
        ["models": [modelEntry(alias: alias, name: name, context: context, supportsImages: supportsImages, supportsAudio: supportsAudio)]]
    }

    static func modelEntry(alias: String, name: String, context: Int, supportsImages: Bool, supportsAudio: Bool) -> [String: Any] {
        [
            "slug": alias,
            "display_name": name + " · Local",
            "description": alias == NativeModel.privateCloudComputeAlias
                ? "Runs on this Mac when the request fits. Larger requests can be sent to Apple Private Cloud Compute."
                : "Runs locally on this Mac.",
            "default_reasoning_level": "none",
            "supported_reasoning_levels": [["effort": "none", "description": "Standard generation"]],
            "shell_type": "shell_command",
            "visibility": "list",
            "supported_in_api": true,
            "priority": 1,
            "base_instructions": "You are a coding assistant. Use tools when they are needed to answer the user.",
            "truncation_policy": ["mode": "tokens", "limit": min(context / 4, 4096)],
            "context_window": context,
            "max_context_window": context,
            "effective_context_window_percent": 90,
            "input_modalities": ["text"] + (supportsImages ? ["image"] : []) + (supportsAudio ? ["audio"] : []),
            "supports_search_tool": false,
            "support_verbosity": false,
            "supports_reasoning_summary_parameter": false,
            "experimental_supported_tools": [] as [String]
        ]
    }

    static func writeCatalog(alias: String, name: String, context: Int, to file: URL) throws {
        try writeJSON(modelCatalog(alias: alias, name: name, context: context), to: file)
    }

    private static func writeJSON(_ value: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// Codex edits TOML through its own parser and uses the layer version to detect competing writes.
final class CodexRPC {
    fileprivate struct ConfigVersionConflict: LocalizedError {
        let errorDescription: String?
    }

    struct UserConfig {
        let values: [String: Any]
        let effective: [String: Any]
        let path: String
        let version: String

        func value(at path: String) -> Any {
            Self.lookup(path, in: values)
        }

        func effectiveValue(at path: String) -> Any { Self.lookup(path, in: effective) }

        private static func lookup(_ path: String, in values: [String: Any]) -> Any {
            var value: Any = values
            for component in path.split(separator: ".") {
                value = (value as? [String: Any])?[String(component)] ?? NSNull()
            }
            return value
        }
    }

    var executable: URL? { process.executableURL }
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var responseBuffer = Data()
    private var nextID = 0

    init(executable: URL, home: URL?) throws {
        if let home {
            var environment = ProcessInfo.processInfo.environment
            environment["CODEX_HOME"] = home.path
            process.environment = environment
        }
        process.executableURL = executable
        process.arguments = ["app-server", "--stdio"]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw LoopError("Could not open the Codex settings pipe.")
        }
        try process.run()
        do {
            _ = try call("initialize", ["clientInfo": ["name": "lit_local_loop", "version": "0.1.0"], "capabilities": ["experimentalApi": true]])
            try send(["method": "initialized"])
        } catch {
            close()
            throw error
        }
    }

    func close() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    func userConfig() throws -> UserConfig {
        let result = try call("config/read", ["includeLayers": true])
        let layers = result["layers"] as? [[String: Any]] ?? []
        for layer in layers {
            if let name = layer["name"] as? [String: Any], name["type"] as? String == "user",
               let values = layer["config"] as? [String: Any],
               let path = name["file"] as? String, let version = layer["version"] as? String {
                return UserConfig(values: values, effective: result["config"] as? [String: Any] ?? values, path: path, version: version)
            }
        }
        throw LoopError("Codex did not return the user configuration layer.")
    }

    func providerSelection() throws -> (id: String, canChange: Bool) {
        let result = try call("modelProvider/list", [:])
        guard let id = result["defaultProviderId"] as? String, let canChange = result["canChangeDefault"] as? Bool else {
            throw LoopError("Codex did not report a default provider.")
        }
        return (id, canChange)
    }

    func nativeOpenAIEndpoint(config: UserConfig) throws -> URL {
        let response = try call("account/read", ["refreshToken": false])
        let account = response["account"] as? [String: Any]
        switch account?["type"] as? String {
        case "chatgpt", "chatgptAuthTokens":
            let base = (config.effectiveValue(at: "chatgpt_base_url") as? String ?? "https://chatgpt.com/backend-api").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard base == "https://chatgpt.com/backend-api" else { throw LoopError("This ChatGPT workspace uses a custom endpoint. Its routing was preserved.") }
            return URL(string: "https://chatgpt.com/backend-api/codex")!
        case "apiKey": return URL(string: "https://api.openai.com/v1")!
        default: throw LoopError("Sign in to OpenAI in Codex before enabling the shared picker.")
        }
    }

    func modelIDs(provider: String? = nil) throws -> [String] {
        var params: [String: Any] = provider.map { ["modelProvider": $0] } ?? [:]
        var ids: [String] = []
        var cursors = Set<String>()
        while true {
            let result = try call("model/list", params)
            let models = result["data"] as? [[String: Any]] ?? []
            ids += models.compactMap { $0["id"] as? String }
            guard let cursor = result["nextCursor"] as? String else { return ids }
            guard cursors.insert(cursor).inserted else { throw LoopError("Codex returned a repeated model list page.") }
            params["cursor"] = cursor
        }
    }

    func write(_ edits: [String: Any], using config: UserConfig) throws {
        _ = try call("config/batchWrite", [
            "filePath": config.path,
            "expectedVersion": config.version,
            "edits": edits.sorted(by: { $0.key < $1.key }).map {
                ["keyPath": $0.key, "value": $0.value, "mergeStrategy": "replace"]
            }
        ])
    }

    private func call(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        nextID += 1
        try send(["id": nextID, "method": method, "params": params])
        while true {
            let line = try readLine()
            guard let message = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                  message["id"] as? Int == nextID else { continue }
            if let error = message["error"] as? [String: Any] {
                let description = error["message"] as? String ?? "Codex rejected the settings update."
                if let data = error["data"] as? [String: Any], data["config_write_error_code"] as? String == "configVersionConflict" {
                    throw ConfigVersionConflict(errorDescription: description)
                }
                throw LoopError(description)
            }
            guard let result = message["result"] as? [String: Any] else {
                throw LoopError("Codex returned an invalid settings response.")
            }
            return result
        }
    }

    private func send(_ message: [String: Any]) throws {
        var line = try JSONSerialization.data(withJSONObject: message)
        line.append(10)
        try input.fileHandleForWriting.write(contentsOf: line)
    }

    private func readLine() throws -> Data {
        while true {
            if let end = responseBuffer.firstIndex(of: 10) {
                let line = responseBuffer.prefix(upTo: end)
                responseBuffer.removeSubrange(...end)
                return line
            }
            let handle = output.fileHandleForReading
            var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let status = poll(&descriptor, 1, 15_000)
            if status < 0 && errno == EINTR { continue }
            guard status > 0 else {
                throw LoopError("The Codex settings service did not reply in time.")
            }
            let bytes = handle.availableData
            guard !bytes.isEmpty else {
                throw LoopError("The Codex settings service closed before it replied.")
            }
            responseBuffer.append(bytes)
        }
    }
}
