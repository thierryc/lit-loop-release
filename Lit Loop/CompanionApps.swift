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

/// The router lists cached GGUF models without loading their weights.
struct LlamaServerCatalog: Sendable, Equatable {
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
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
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

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
