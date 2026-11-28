import Foundation

struct VisualState: Sendable, Equatable, Codable {
    let title: String
    let revision: Int
    let json: String?
    let path: String
}

enum VisualStateError: LocalizedError, Sendable {
    case unavailable
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: "Saved visual state is unavailable."
        case .refused(let message): message
        }
    }
}

actor VisualStateStore {
    typealias SurfaceID = UUID
    typealias Reader = @Sendable (VisualID) async throws -> VisualState
    typealias Writer = @Sendable (VisualID, String) async throws -> VisualState

    private struct Pending {
        let json: String
        let origin: SurfaceID
        var waiters: [CheckedContinuation<Result<VisualState, VisualStateError>, Never>]
    }

    static let maximumVisuals = 64
    private let read: Reader
    private let write: Writer
    private var cache: [VisualID: VisualState] = [:]
    private var recent: [VisualID] = []
    private var listeners: [VisualID: [SurfaceID: AsyncStream<VisualState>.Continuation]] = [:]
    private var lastVisible: [VisualID: VisualState] = [:]
    private var pending: [VisualID: Pending] = [:]
    private var timers: [VisualID: Task<Void, Never>] = [:]
    private var writing: [VisualID: Pending] = [:]
    private var flushes: [VisualID: Task<Result<VisualState, VisualStateError>, Never>] = [:]
    private var pendingChanges: [VisualID: Int] = [:]
    private var reads: [VisualID: Task<VisualState, any Error>] = [:]
    private var generation: UInt64 = 0
    private var connected = true

    init(read: @escaping Reader, write: @escaping Writer) {
        self.read = read
        self.write = write
    }

    func load(_ id: VisualID) async throws(VisualStateError) -> VisualState {
        guard connected else { throw .unavailable }
        if let state = cache[id] {
            remember(id)
            return visible(id, base: state)
        }
        return try await refresh(id, notify: false)
    }

    func known(in conversation: ConversationAddress) -> [VisualID: VisualState] {
        cache.filter { $0.key.conversation == conversation }
    }

    func known(_ id: VisualID) -> VisualState? { cache[id] }

    func save(_ json: String, for id: VisualID, from surface: SurfaceID) async throws(VisualStateError) -> VisualState {
        _ = try await load(id)
        guard connected, let base = cache[id] else { throw .unavailable }
        guard pending[id, default: Pending(json: json, origin: surface, waiters: [])].waiters.count < Self.maximumVisuals else {
            throw .refused("This visual has too many pending saves.")
        }
        let result: Result<VisualState, VisualStateError> = await withCheckedContinuation { continuation in
            let waiters = (pending[id]?.waiters ?? []) + [continuation]
            pending[id] = Pending(json: json, origin: surface, waiters: waiters)
            publish(visible(id, base: base), for: id, excluding: surface)
            schedule(id)
        }
        return try result.get()
    }

    func flush(_ conversation: ConversationAddress) async throws(VisualStateError) {
        let ids = Set(pending.keys).union(writing.keys).filter { $0.conversation == conversation }
        for id in ids {
            while pending[id] != nil || writing[id] != nil {
                if let result = await flushOne(id) { _ = try result.get() }
            }
        }
    }

    func flushAll() async {
        for conversation in Set(pending.keys.map(\.conversation) + writing.keys.map(\.conversation)) {
            try? await flush(conversation)
        }
    }

    private func schedule(_ id: VisualID) {
        timers[id]?.cancel()
        timers[id] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            _ = await self?.flushOne(id)
        }
    }

    private func flushOne(_ id: VisualID) async -> Result<VisualState, VisualStateError>? {
        if let existing = flushes[id] { return await existing.value }
        timers.removeValue(forKey: id)?.cancel()
        guard let batch = pending.removeValue(forKey: id) else { return nil }
        writing[id] = batch
        let fence = generation
        let operation = Task { [write] in
            let result: Result<VisualState, VisualStateError>
            do { result = .success(try await write(id, batch.json)) }
            catch { result = .failure(.refused(error.localizedDescription)) }
            return finish(result, for: id, fence: fence)
        }
        flushes[id] = operation
        return await operation.value
    }

    private func finish(_ result: Result<VisualState, VisualStateError>, for id: VisualID,
                        fence: UInt64) -> Result<VisualState, VisualStateError> {
        guard fence == generation, let batch = writing.removeValue(forKey: id) else { return .failure(.unavailable) }
        flushes[id] = nil
        if case .success(let state) = result, state.revision > (cache[id]?.revision ?? -1) {
            store(state, for: id)
        }
        if let current = cache[id] {
            if case .failure = result { publish(visible(id, base: current), for: id, excluding: nil) }
        }
        if let revision = pendingChanges.removeValue(forKey: id) {
            Task { await changed(id, revision: revision) }
        }
        if pending[id] != nil { schedule(id) }
        for waiter in batch.waiters { waiter.resume(returning: result) }
        return result
    }

    func updates(for id: VisualID, to surface: SurfaceID) -> AsyncStream<VisualState> {
        let (stream, continuation) = AsyncStream.makeStream(of: VisualState.self, bufferingPolicy: .bufferingNewest(1))
        listeners[id, default: [:]][surface] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.stop(id, surface: surface) }
        }
        if let state = cache[id] { lastVisible[id] = visible(id, base: state) }
        return stream
    }

    private func stop(_ id: VisualID, surface: SurfaceID) {
        listeners[id]?[surface] = nil
        if listeners[id]?.isEmpty == true {
            listeners[id] = nil
            lastVisible[id] = nil
        }
        trim()
    }

    func changed(_ id: VisualID, revision: Int) async {
        guard connected, revision > (cache[id]?.revision ?? -1) else { return }
        if writing[id] != nil {
            pendingChanges[id] = max(pendingChanges[id] ?? 0, revision)
            return
        }
        guard listeners[id] != nil || pending[id] != nil else {
            cache[id] = nil
            recent.removeAll { $0 == id }
            return
        }
        _ = try? await refresh(id, notify: true, atLeast: revision)
    }

    func connectionLost() {
        generation &+= 1
        connected = false
        let active = Set(cache.keys).union(pending.keys).union(writing.keys).union(reads.keys)
        for id in active { invalidate(id) }
    }

    func connectionRestored() async {
        guard !connected else { return }
        connected = true
        let ids = Array(listeners.keys)
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { _ = try? await self.refresh(id, notify: true) } }
        }
    }

    func forget(_ conversation: ConversationAddress) {
        let active = Set(cache.keys).union(listeners.keys).union(pending.keys).union(writing.keys).union(reads.keys)
        for id in active where id.conversation == conversation {
            listeners.removeValue(forKey: id)?.values.forEach { $0.finish() }
            lastVisible[id] = nil
            invalidate(id)
        }
    }

    private func invalidate(_ id: VisualID) {
        reads.removeValue(forKey: id)?.cancel()
        timers.removeValue(forKey: id)?.cancel()
        flushes.removeValue(forKey: id)?.cancel()
        for batch in [pending.removeValue(forKey: id), writing.removeValue(forKey: id)].compactMap({ $0 }) {
            for waiter in batch.waiters { waiter.resume(returning: .failure(.unavailable)) }
        }
        cache[id] = nil
        pendingChanges[id] = nil
        recent.removeAll { $0 == id }
    }

    private func refresh(_ id: VisualID, notify: Bool, atLeast minimum: Int = 0) async throws(VisualStateError) -> VisualState {
        guard connected else { throw .unavailable }
        let fence = generation
        let request = reads[id] ?? Task { try await read(id) }
        reads[id] = request
        let result = await request.result
        guard fence == generation, connected, !request.isCancelled else { throw .unavailable }
        if reads[id] == request { reads[id] = nil }
        let state: VisualState
        switch result {
        case .success(let next) where next.revision >= minimum: state = next
        case .success, .failure:
            if cache[id].map({ $0.revision < minimum }) == true { invalidate(id) }
            throw .unavailable
        }
        if cache[id].map({ $0.revision < state.revision }) ?? true { store(state, for: id) }
        let value = visible(id, base: cache[id] ?? state)
        if notify { publish(value, for: id, excluding: nil) }
        else if lastVisible[id] == nil, listeners[id] != nil { lastVisible[id] = value }
        return value
    }

    private func visible(_ id: VisualID, base: VisualState) -> VisualState {
        let newValue = pending[id]?.json ?? writing[id]?.json
        guard let newValue else { return base }
        return VisualState(title: base.title, revision: base.revision, json: newValue, path: base.path)
    }

    private func store(_ state: VisualState, for id: VisualID) {
        cache[id] = state
        remember(id)
        trim()
    }

    private func remember(_ id: VisualID) {
        recent.removeAll { $0 == id }
        recent.append(id)
    }

    private func trim() {
        while cache.count > Self.maximumVisuals,
              let index = recent.firstIndex(where: { listeners[$0] == nil && pending[$0] == nil && writing[$0] == nil }) {
            cache.removeValue(forKey: recent.remove(at: index))
        }
    }

    private func publish(_ state: VisualState, for id: VisualID, excluding origin: SurfaceID?) {
        guard let live = listeners[id] else { return }
        let previous = lastVisible.updateValue(state, forKey: id)
        guard previous?.json != state.json || (previous == nil && state.json != nil) else { return }
        for (surface, continuation) in live where surface != origin { continuation.yield(state) }
    }
}

struct VisualStateChange: Decodable, Sendable {
    let threadId: String
    let title: String
    let revision: Int
}
