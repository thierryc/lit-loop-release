import Foundation
import Observation

struct LocalModelDescriptor: Sendable, Equatable, Codable {
    let alias: String
    let name: String
    let context: Int
    var supportsImages = false
    var supportsAudio = false

    var catalogEntry: [String: Any] {
        CodexIntegration.modelEntry(alias: alias, name: name, context: context,
                                    supportsImages: supportsImages, supportsAudio: supportsAudio)
    }
}

/// Serializes MLX inference across listeners so a model switch can evict the
/// previous weights after its last stream has finished.
@MainActor
final class MLXRequestQueue {
    private var busy = false
    private weak var previous: ModelRuntime?
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []

    func acquire(_ runtime: ModelRuntime) async throws {
        try Task.checkCancellation()
        if busy {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { waiters.append((id, $0)) }
            } onCancel: {
                Task { @MainActor in
                    if let i = self.waiters.firstIndex(where: { $0.0 == id }) {
                        self.waiters.remove(at: i).1.resume(throwing: CancellationError())
                    }
                }
            }
        }
        busy = true
        if previous !== runtime { await previous?.evict() }
        previous = runtime
    }

    func release() {
        if waiters.isEmpty { busy = false }
        else { waiters.removeFirst().1.resume() }
    }
}

@MainActor @Observable
final class ServingLibrary {
    struct Entry {
        let descriptor: LocalModelDescriptor
        let runtime: ModelRuntime
    }
    var entries: [Entry] = []
    var descriptors: [LocalModelDescriptor] { entries.map(\.descriptor) }
    func entry(_ alias: String) -> Entry? { entries.first { $0.descriptor.alias == alias } }
}

/// Listener lifetime is independent from the model's memory residency.
@MainActor @Observable
final class ModelRuntime {
    let context: Int
    let supportsImages: Bool
    let acceptsAudio: Bool
    private(set) var isResident: Bool
    private(set) var isLoading = false
    private let queue: MLXRequestQueue?
    private var model: NativeModel?
    private let loadModel: @MainActor () async throws -> NativeModel
    private var delay: Duration?
    @ObservationIgnored private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var requests = 0
    private var closed = false
    @ObservationIgnored private var load: Task<Void, Error>?
    @ObservationIgnored private var eviction: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var streams: [UUID: Task<Void, Never>] = [:]

    init(descriptor: LocalModelDescriptor, queue: MLXRequestQueue?, idleDelay: Duration?,
         load: @escaping @MainActor () async throws -> NativeModel) {
        context = descriptor.context
        supportsImages = descriptor.supportsImages
        acceptsAudio = descriptor.supportsAudio
        isResident = false
        self.queue = queue
        delay = idleDelay
        loadModel = load
    }

    var status: String {
        if isLoading { return "Loading" }
        return isResident ? "Loaded" : "Available on demand"
    }

    fileprivate func evict() async {
        timer?.cancel()
        if let old = model {
            model = nil
            isResident = false
            eviction = Task { await old.release() }
        }
        await eviction?.value
    }

    func setIdleDelay(_ delay: Duration?) {
        self.delay = delay
        scheduleIdle()
    }

    private func scheduleIdle() {
        timer?.cancel()
        guard requests == 0, !closed, queue != nil, model != nil, let delay else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.requests == 0 else { return }
            await self.evict()
        }
    }

    private func withModel<T>(_ operation: (NativeModel) async throws -> T) async throws -> T {
        guard !closed else { throw CancellationError() }
        try await queue?.acquire(self)
        defer { queue?.release() }
        requests += 1
        timer?.cancel()
        defer {
            requests -= 1
            if requests == 0 {
                for waiter in drainWaiters { waiter.resume() }
                drainWaiters.removeAll()
                scheduleIdle()
            }
        }
        await eviction?.value
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        if model?.workerIsUsable?() == false { await evict() }
        if model == nil {
            if load == nil {
                isLoading = true
                load = Task {
                    defer { load = nil; isLoading = false }
                    let result = try await loadModel()
                    guard !closed else { await result.release(); throw CancellationError() }
                    model = result
                    isResident = true
                }
            }
            try await load?.value
        }
        try Task.checkCancellation()
        guard let model else { throw CancellationError() }
        do {
            let result = try await operation(model)
            try Task.checkCancellation()
            return result
        } catch {
            if let workerIsUsable = model.workerIsUsable, Task.isCancelled || !workerIsUsable() { await evict() }
            throw error
        }
    }

    func events(_ data: Data) -> AsyncThrowingStream<NativeEvent, Error> {
        let id = UUID()
        let (result, out) = AsyncThrowingStream<NativeEvent, Error>.makeStream()
        let task = Task {
            defer { streams[id] = nil }
            do {
                try await withModel { model in
                    for try await part in model.events(data) {
                        try Task.checkCancellation()
                        out.yield(part)
                    }
                }
                out.finish()
            } catch { out.finish(throwing: error) }
        }
        streams[id] = task
        out.onTermination = { _ in task.cancel() }
        return result
    }

    func respond(_ text: String) async throws -> String {
        try await withModel { try await $0.respond(text) }
    }

    func transcribe(_ file: URL, language: String? = nil) async throws -> String {
        try await withModel { engine in
            guard let transcribe = engine.transcribe else { throw LoopError("Start a transcription model first.") }
            return try await transcribe(file, language)
        }
    }

    func close() async {
        closed = true
        timer?.cancel()
        let pending = load
        pending?.cancel()
        let activeStreams = Array(streams.values)
        for task in activeStreams { task.cancel() }
        for task in activeStreams { await task.value }
        _ = await pending?.result
        if requests > 0 { await withCheckedContinuation { drainWaiters.append($0) } }
        await evict()
    }
}
