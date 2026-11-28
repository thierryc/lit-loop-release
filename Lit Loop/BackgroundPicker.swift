import Darwin
import Foundation
import ServiceManagement

/// Keeps the shared Codex endpoint at the same address while the windowed app is closed.
struct BackgroundPicker: Sendable {
    static let launchArgument = "--codex-picker-router"
    private static let plistName = "studio.litsquare.LitLocalLoop.codex-picker.plist"

    struct Service: Sendable {
        let start: @Sendable () async throws -> Void
        let stop: @Sendable () async throws -> Void

        static let launchAgent = Self(start: {
            let service = SMAppService.agent(plistName: BackgroundPicker.plistName)
            if service.status == .enabled { try await service.unregister() }
            guard service.status != .requiresApproval else {
                throw ApprovalRequired()
            }
            do { try service.register() }
            catch {
                if service.status == .requiresApproval { throw ApprovalRequired() }
                throw error
            }
            if service.status == .requiresApproval { throw ApprovalRequired() }
        }, stop: {
            let service = SMAppService.agent(plistName: BackgroundPicker.plistName)
            if service.status == .enabled || service.status == .requiresApproval { try await service.unregister() }
        })
    }

    private struct ApprovalRequired: LocalizedError {
        var errorDescription: String? {
            "Allow Lit Loop to run in the background in System Settings → General → Login Items & Extensions, then connect again."
        }
    }

    private struct Owner: Codable, Equatable, Sendable {
        let pid: Int32
        let seconds: UInt64
        let microseconds: UInt64

        init?(_ pid: Int32) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            self.pid = pid
            seconds = info.pbi_start_tvsec
            microseconds = info.pbi_start_tvusec
        }

        var isRunning: Bool { Owner(pid) == self }
    }

    private struct ActiveRuntime: Codable, Sendable {
        let runtime: SharedPickerRouter.Runtime
        let owner: Owner

        init(_ runtime: SharedPickerRouter.Runtime) throws {
            guard let owner = Owner(getpid()) else { throw LoopError("Could not identify the Lit Loop model server process.") }
            self.runtime = runtime
            self.owner = owner
        }
    }

    private struct Settings: Codable, Sendable {
        let id: UUID
        let port: Int
        var routes: SharedPickerRouter.Routes
        var active: ActiveRuntime?

        var endpoint: URL { URL(string: "http://127.0.0.1:\(port)/\(id.uuidString.lowercased())/v1")! }
        var liveRuntime: SharedPickerRouter.Runtime? {
            guard let active, active.owner.isRunning else { return nil }
            return active.runtime
        }
    }

    private struct Store: Sendable {
        let support: URL
        private var folder: URL { support.appending(path: "Codex Picker Router", directoryHint: .isDirectory) }
        var file: URL { folder.appending(path: "settings.json") }

        func withLock<T>(_ operation: () throws -> T) throws -> T {
            let fm = FileManager.default
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            let descriptor = open(folder.appending(path: "lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw LoopError("Couldn’t open the Codex picker lock.") }
            defer { close(descriptor) }
            guard flock(descriptor, LOCK_EX) == 0 else { throw LoopError("Couldn’t lock the Codex picker settings.") }
            return try operation()
        }

        func read() throws -> Settings {
            let settings = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: file))
            guard (1024...65535).contains(settings.port) else { throw LoopError("The Codex picker port is invalid.") }
            let upstream = settings.routes.openAI
            // Production routes come from Codex's native provider. Loopback also supports isolated tests.
            guard ["https://api.openai.com/v1", "https://chatgpt.com/backend-api/codex"].contains(upstream.absoluteString)
                    || upstream.scheme == "http" && upstream.host == "127.0.0.1" else {
                throw LoopError("The saved Codex cloud endpoint is invalid.")
            }
            if let runtime = settings.active?.runtime {
                guard runtime.endpoint.scheme == "http", runtime.endpoint.host == "127.0.0.1",
                      runtime.endpoint.path == "/v1", let port = runtime.endpoint.port,
                      (1024...65535).contains(port), !runtime.key.isEmpty else {
                    throw LoopError("The saved Lit Loop model endpoint is invalid.")
                }
            }
            return settings
        }

        func write(_ settings: Settings) throws {
            try JSONEncoder().encode(settings).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }

        func remove() throws {
            do { try FileManager.default.removeItem(at: file) }
            catch CocoaError.fileNoSuchFile {}
        }
    }

    let support: URL
    let service: Service
    private var store: Store { Store(support: support) }

    var hasOtherModelServer: Bool {
        guard let active = (try? store.read())?.active else { return false }
        return active.owner.isRunning && active.owner.pid != getpid()
    }

    func start(routes: SharedPickerRouter.Routes, runtime: SharedPickerRouter.Runtime) async throws -> CodexPickerConnection {
        guard let port = (0..<10).lazy.map({ _ in Int.random(in: 49152...65535) }).first(where: {
            (try? LoopbackPort.check($0)) != nil
        }) else { throw LoopError("Could not find a port for the background Codex picker. Try again.") }
        let settings = try Settings(id: UUID(), port: port, routes: routes, active: ActiveRuntime(runtime))
        try store.withLock {
            guard !hasOtherModelServer else { throw LoopError("Another copy of Lit Loop is serving the Codex picker.") }
            try store.write(settings)
        }
        do {
            try await service.start()
            try await waitForEndpoint(settings.endpoint)
            return CodexPickerConnection(background: self, endpoint: settings.endpoint, routes: settings.routes)
        } catch {
            // Keep the approval entry in System Settings so the user can enable the service.
            try? await stop(at: settings.endpoint, unregisterService: !(error is ApprovalRequired))
            throw error
        }
    }

    func resume(at endpoint: URL) async throws -> CodexPickerConnection {
        guard !hasOtherModelServer else { throw LoopError("Another copy of Lit Loop is serving the Codex picker.") }
        let settings = try settings(at: endpoint)
        try await waitForEndpoint(endpoint)
        return CodexPickerConnection(background: self, endpoint: endpoint, routes: settings.routes)
    }

    private func settings(at endpoint: URL) throws -> Settings {
        let settings = try store.read()
        guard settings.endpoint == endpoint else { throw LoopError("The background Codex connection changed. Disconnect and reconnect.") }
        return settings
    }

    func replaceRoutes(_ routes: SharedPickerRouter.Routes, at endpoint: URL) throws {
        try store.withLock {
            var settings = try settings(at: endpoint)
            settings.routes = routes
            try store.write(settings)
        }
    }

    func attach(_ runtime: SharedPickerRouter.Runtime, at endpoint: URL) throws {
        try store.withLock {
            guard !hasOtherModelServer else { throw LoopError("Another copy of Lit Loop is serving the Codex picker.") }
            var settings = try settings(at: endpoint)
            settings.active = try ActiveRuntime(runtime)
            try store.write(settings)
        }
    }

    func pause(at endpoint: URL) throws {
        try store.withLock {
            var settings = try settings(at: endpoint)
            guard let active = settings.active, active.owner == Owner(getpid()) else { return }
            settings.active = nil
            try store.write(settings)
        }
    }

    func stop(at endpoint: URL? = nil, unregisterService: Bool = true) async throws {
        let removed = try store.withLock {
            if let endpoint, (try? store.read().endpoint) != endpoint { return false }
            try store.remove()
            return true
        }
        if removed && unregisterService { try await service.stop() }
    }

    private func waitForEndpoint(_ endpoint: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if await CodexIntegration.isPickerEndpointActive(endpoint) { return }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        throw LoopError("The background Codex picker could not start. Check that Lit Loop can run in the background.")
    }

    static func run(support: URL) async throws {
        let store = Store(support: support)
        guard FileManager.default.fileExists(atPath: store.file.path) else { return }
        let initial = try store.read()
        let router = SharedPickerRouter(routes: initial.routes) {
            let updated = try store.read()
            guard updated.id == initial.id else { throw LoopError("The background Codex connection changed.") }
            return .init(routes: updated.routes, runtime: updated.liveRuntime)
        }
        let listener = try await router.start(port: initial.port, id: initial.id)
        let monitor = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if (try? store.read().id) != initial.id {
                    listener.task.cancel()
                    return
                }
            }
        }
        await listener.task.value
        monitor.cancel()
        if (try? store.read().id) == initial.id { throw LoopError("The background Codex picker stopped.") }
    }
}

struct CodexPickerConnection: Sendable {
    let endpoint: URL
    let routing: SharedPickerRouter.RoutingTable
    let background: BackgroundPicker?
    private let listener: SharedPickerRouter.Listener?

    init(_ listener: SharedPickerRouter.Listener) {
        self.listener = listener
        self.endpoint = listener.endpoint
        self.routing = listener.routing
        self.background = nil
    }

    init(background: BackgroundPicker, endpoint: URL, routes: SharedPickerRouter.Routes) {
        self.background = background
        self.endpoint = endpoint
        self.routing = .init(routes)
        self.listener = nil
    }

    func replaceRoutes(_ routes: SharedPickerRouter.Routes) async throws {
        try background?.replaceRoutes(routes, at: endpoint)
        await routing.replace(with: routes)
    }

    func stop() async throws {
        if let background { try await background.stop(at: endpoint) }
        else { await listener?.stop() }
    }

    func cancelForegroundListener() { listener?.task.cancel() }
}
