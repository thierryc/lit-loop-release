import AppKit
import SwiftUI

enum CompanionApp: CaseIterable {
    case llama, ollama

    var name: String { self == .llama ? "Llama App" : "Ollama" }
    var bundleID: String { self == .llama ? "app.llama.Llama" : "com.electron.ollama" }

    func isRunning(in applications: [NSRunningApplication]) -> Bool {
        applications.contains { app in
            guard app.bundleIdentifier == bundleID, !app.isTerminated, let url = app.bundleURL else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    var downloadURL: URL {
        self == .llama ? URL(string: "https://github.com/ggml-org/Llama-macOS/releases")! : URL(string: "https://ollama.com/download/mac")!
    }
}

enum TerminalCommand {
    @MainActor
    static func open(_ contents: String) async throws {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw LoopError("Terminal is unavailable.")
        }
        let script = FileManager.default.temporaryDirectory.appending(path: "Lit-Loop-\(UUID().uuidString).command")
        try Data(contents.utf8).write(to: script, options: .withoutOverwriting)
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            _ = try await NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: .init())
        } catch {
            try? FileManager.default.removeItem(at: script)
            throw error
        }
    }
}

enum ClaudeCodeLauncher {
    static func script(executable: URL, folder: URL, port: Int, key: String, model: String, allTools: Bool = false) -> String {
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        return """
        #!/bin/zsh
        /bin/rm -f -- "$0"
        cd -- \(quote(folder.path)) || exit 1
        unset ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY
        export ANTHROPIC_BASE_URL=http://127.0.0.1:\(port)
        export NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost"
        export ANTHROPIC_API_KEY=\(quote(key))
        export ANTHROPIC_MODEL=\(quote(model))
        export ANTHROPIC_DEFAULT_HAIKU_MODEL="$ANTHROPIC_MODEL" ANTHROPIC_DEFAULT_SONNET_MODEL="$ANTHROPIC_MODEL" ANTHROPIC_DEFAULT_OPUS_MODEL="$ANTHROPIC_MODEL"
        export CLAUDE_CODE_SUBAGENT_MODEL="$ANTHROPIC_MODEL" CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 CLAUDE_CODE_MAX_OUTPUT_TOKENS=512 MAX_THINKING_TOKENS=0
        exec \(quote(executable.path)) --bare --setting-sources '' --strict-mcp-config --model "$ANTHROPIC_MODEL" --tools \(allTools ? "default" : "Read") --system-prompt 'You are a local coding assistant. Answer concisely. Use Read when you need to inspect a project file.' "$@"
        """
    }
}

struct CompanionButton: View {
    let app: CompanionApp
    @Environment(\.scenePhase) private var scenePhase
    @State private var installedURL: URL?
    @State private var checked = false

    var body: some View {
        Button(checked ? "\(installedURL == nil ? "Get" : "Open") \(app.name)" : app.name) {
            Task {
                let url = await resolveInstalledURL()
                installedURL = url
                NSWorkspace.shared.open(url ?? app.downloadURL)
            }
        }
        .disabled(!checked)
        .task(id: scenePhase) {
            guard scenePhase == .active || !checked else { return }
            let url = await resolveInstalledURL()
            guard !Task.isCancelled else { return }
            installedURL = url
            checked = true
        }
    }

    private func resolveInstalledURL() async -> URL? {
        let id = app.bundleID
        return await Task.detached { NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) }.value
    }
}

struct OllamaContextReport: Sendable {
    struct PickerModel: Sendable {
        let name: String
        let context: Int?
    }

    struct Row: Identifiable, Sendable {
        let name: String
        let pickerContext: Int?
        let allocatedContext: Int?
        let isLoaded: Bool
        let modelMaximum: Int?
        let modelOverride: Int?
        let supportsTools: Bool

        var codexContext: Int {
            // An idle local model may run below its architecture limit when it loads.
            let budget = allocatedContext ?? modelOverride ?? (isCloud ? modelMaximum : nil) ?? 4096
            return min(budget, modelMaximum ?? budget)
        }
        var id: String { name }
        var isCloud: Bool { name.hasSuffix(":cloud") }
    }

    let rows: [Row]
    let serverResponded: Bool

    static func fetch(server: URL?, picker: [PickerModel], includeRunningOnlyModels: Bool = true) async -> Self {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: LocalCompanionNoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        func request(_ path: String, model: String? = nil) async throws -> Data {
            guard let server else { throw LoopError("Ollama’s local address is unavailable.") }
            var request = URLRequest(url: server.appending(path: path))
            if let model {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model])
            }
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw LoopError("Ollama did not return its context information.")
            }
            return data
        }

        let runningData = try? await request("api/ps")
        let running = runningData.flatMap { try? decodeRunning($0) }
        var names = Set<String>()
        let extra = includeRunningOnlyModels ? running?.map(\.name) ?? [] : []
        let visible = (picker.map(\.name) + extra)
            .filter { names.insert(modelKey($0)).inserted }
        var rows: [Row] = []
        for name in visible.sorted() {
            guard !Task.isCancelled else { break }
            let key = modelKey(name)
            let loaded = running?.first { modelKey($0.name) == key }
            let model = picker.first { modelKey($0.name) == key }
            var limits: (maximum: Int?, override: Int?, tools: Bool) = (nil, nil, false)
            if running != nil, (!includeRunningOnlyModels || !name.hasSuffix(":cloud")),
               let data = try? await request("api/show", model: name) {
                limits = decodeModelLimits(data)
            }
            rows.append(.init(name: name, pickerContext: positive(model?.context),
                              allocatedContext: positive(loaded?.context), isLoaded: loaded != nil,
                              modelMaximum: limits.maximum, modelOverride: limits.override, supportsTools: limits.tools))
        }
        return Self(rows: rows, serverResponded: running != nil)
    }

    static func decodeRunning(_ data: Data) throws -> [(name: String, context: Int?)] {
        struct Model: Decodable {
            let name: String?
            let model: String?
            let contextLength: Int?
        }
        struct Inventory: Decodable { let models: [Model] }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Inventory.self, from: data).models.compactMap {
            guard let name = $0.name ?? $0.model, !name.isEmpty else { return nil }
            return (name, positive($0.contextLength))
        }
    }

    static func decodeModelLimits(_ data: Data) -> (maximum: Int?, override: Int?, tools: Bool) {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (nil, nil, false) }
        let info = json["model_info"] as? [String: Any] ?? [:]
        let maximum = (info["general.architecture"] as? String).flatMap { info[$0 + ".context_length"] as? Int }
        let overrides = (json["parameters"] as? String ?? "").split(whereSeparator: \.isNewline).compactMap { line -> Int? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, fields[0] == "num_ctx" else { return nil }
            return positive(Int(fields[1]))
        }
        let tools = (json["capabilities"] as? [String])?.contains("tools") == true
        return (positive(maximum), overrides.last, tools)
    }

    private static func positive(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    private static func modelKey(_ name: String) -> String {
        name.split(separator: "/").last?.contains(":") == true ? name : name + ":latest"
    }
}

/// The router lists cached GGUF models without loading their weights.
struct LlamaServerCatalog: Sendable, Equatable, Codable {
    let port: Int
    let models: [LocalModelDescriptor]

    var endpoint: URL { LocalResponsesClient.endpoint(port: port) }

    static func fetch() async throws -> Self {
        let setting = UserDefaults(suiteName: CompanionApp.llama.bundleID)?.integer(forKey: "serverPort") ?? 0
        let port = (1024...65535).contains(setting) ? setting : 9931
        let url = LocalResponsesClient.endpoint(port: port).deletingLastPathComponent().appending(path: "models")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: LocalCompanionNoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw LoopError("Llama App did not return its model list. Check its server settings.")
        }
        return try decode(data, port: port)
    }

    static func decode(_ data: Data, port: Int) throws -> Self {
        struct Inventory: Decodable {
            struct Model: Decodable {
                struct Architecture: Decodable {
                    let inputModalities: [String]?
                    let outputModalities: [String]?
                }
                let id: String
                let contextLength: Int?
                let architecture: Architecture?
            }
            let data: [Model]
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let inventory = try decoder.decode(Inventory.self, from: data)
        var seen = Set<String>()
        let models = inventory.data.compactMap { model -> LocalModelDescriptor? in
            guard !model.id.isEmpty, model.architecture?.outputModalities?.contains("text") != false,
                  seen.insert(model.id).inserted else { return nil }
            let inputs = model.architecture?.inputModalities ?? ["text"]
            let context = model.contextLength ?? 4096
            return .init(alias: "llama.cpp/" + model.id, name: model.id, context: context > 0 ? context : 4096,
                         supportsImages: inputs.contains("image"), supportsAudio: inputs.contains("audio"))
        }
        return Self(port: port, models: models.sorted { $0.alias < $1.alias })
    }

}

private final class LocalCompanionNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
