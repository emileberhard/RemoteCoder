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
        let id = UUID()
        let json: String
        let origin: SurfaceID
        let waiters: [AsyncStream<Result<VisualState, VisualStateError>>.Continuation]
    }

    struct SaveReceipt: Sendable {
        fileprivate let results: AsyncStream<Result<VisualState, VisualStateError>>

        func value() async throws(VisualStateError) -> VisualState {
            var iterator = results.makeAsyncIterator()
            guard let result = await iterator.next() else { throw .unavailable }
            return try result.get()
        }
    }

    private struct Listener {
        let id = UUID()
        let continuation: AsyncStream<VisualState>.Continuation
    }

    static let maximumVisuals = 64
    private let read: Reader
    private let write: Writer
    private var cache: [VisualID: VisualState] = [:]
    private var recent: [VisualID] = []
    private var listeners: [VisualID: [SurfaceID: Listener]] = [:]
    private var lastVisible: [VisualID: VisualState] = [:]
    private var pending: [VisualID: Pending] = [:]
    private var timers: [VisualID: Task<Void, Never>] = [:]
    private var writing: [VisualID: Pending] = [:]
    private var flushes: [VisualID: Task<Void, Never>] = [:]
    private var pendingChanges: [VisualID: Int] = [:]
    private var changeReads: [VisualID: Task<Void, Never>] = [:]
    private var reads: [VisualID: Task<VisualState, any Error>] = [:]
    private var generation: UInt64 = 0
    private var connected = true

    init(read: @escaping Reader, write: @escaping Writer) {
        self.read = read
        self.write = write
    }

    func load(_ id: VisualID) async throws(VisualStateError) -> VisualState {
        guard connected else { throw .unavailable }
        if let state = cache[id], state.revision >= (pendingChanges[id] ?? 0) {
            remember(id)
            return visible(id, base: state)
        }
        return try await refresh(id, notify: false, atLeast: pendingChanges[id] ?? 0)
    }

    func known(in conversation: ConversationAddress) -> [VisualID: VisualState] {
        cache.filter { $0.key.conversation == conversation && $0.value.revision >= (pendingChanges[$0.key] ?? 0) }
    }

    func known(_ id: VisualID) -> VisualState? {
        guard let state = cache[id], state.revision >= (pendingChanges[id] ?? 0) else { return nil }
        return state
    }

    func save(_ json: String, for id: VisualID, from surface: SurfaceID) async throws(VisualStateError) -> VisualState {
        try await stageSave(json, for: id, from: surface).value()
    }

    func stageSave(_ json: String, for id: VisualID, from surface: SurfaceID) throws(VisualStateError) -> SaveReceipt {
        guard connected else { throw .unavailable }
        let waiters = pending[id]?.waiters ?? []
        guard waiters.count < Self.maximumVisuals else {
            throw .refused("This visual has too many pending saves.")
        }
        let (stream, continuation) = AsyncStream.makeStream(of: Result<VisualState, VisualStateError>.self,
                                                            bufferingPolicy: .bufferingNewest(1))
        pending[id] = Pending(json: json, origin: surface, waiters: waiters + [continuation])
        if let base = cache[id] { publish(visible(id, base: base), for: id, excluding: surface) }
        schedule(id)
        return SaveReceipt(results: stream)
    }

    func flush(_ conversation: ConversationAddress) async {
        let ids = Set(pending.keys).union(writing.keys).filter { $0.conversation == conversation }
        for id in ids {
            while pending[id] != nil || writing[id] != nil { await flushOne(id) }
        }
    }

    func flushAll() async {
        for conversation in Set(pending.keys.map(\.conversation) + writing.keys.map(\.conversation)) {
            await flush(conversation)
        }
    }

    private func schedule(_ id: VisualID) {
        timers[id]?.cancel()
        timers[id] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await self?.flushOne(id)
        }
    }

    private func flushOne(_ id: VisualID) async {
        if let existing = flushes[id] { return await existing.value }
        timers.removeValue(forKey: id)?.cancel()
        guard let batch = pending.removeValue(forKey: id) else { return }
        writing[id] = batch
        let operation = Task { [write] in
            let result: Result<VisualState, VisualStateError>
            do {
                if cache[id] == nil { _ = try await refresh(id, notify: false) }
                try Task.checkCancellation()
                if let base = cache[id] {
                    publish(visible(id, base: base), for: id, excluding: pending[id]?.origin ?? batch.origin)
                }
                result = .success(try await write(id, batch.json))
            } catch let error as VisualStateError {
                result = .failure(error)
            } catch GatewayClient.ClientError.serverError(let message, let code) where code == -32602 || code == -32001 {
                result = .failure(.refused(message))
            } catch {
                result = .failure(.unavailable)
            }
            finish(result, for: id, batchID: batch.id)
        }
        flushes[id] = operation
        await operation.value
    }

    private func finish(_ result: Result<VisualState, VisualStateError>, for id: VisualID, batchID: UUID) {
        guard writing[id]?.id == batchID, let batch = writing.removeValue(forKey: id) else { return }
        flushes[id] = nil
        if case .success(let state) = result, state.revision > (cache[id]?.revision ?? -1) {
            store(state, for: id)
        }
        if let current = cache[id] {
            if case .failure = result { publish(visible(id, base: current), for: id, excluding: nil) }
        }
        if let revision = pendingChanges[id] { changed(id, revision: revision) }
        if pending[id] != nil { schedule(id) }
        for waiter in batch.waiters {
            waiter.yield(result)
            waiter.finish()
        }
    }

    func updates(for id: VisualID, to surface: SurfaceID) -> AsyncStream<VisualState> {
        let (stream, continuation) = AsyncStream.makeStream(of: VisualState.self, bufferingPolicy: .bufferingNewest(1))
        let listener = Listener(continuation: continuation)
        listeners[id, default: [:]].updateValue(listener, forKey: surface)?.continuation.finish()
        let registration = listener.id
        continuation.onTermination = { [weak self] _ in
            Task { await self?.stop(id, surface: surface, registration: registration) }
        }
        if let state = cache[id] { lastVisible[id] = visible(id, base: state) }
        return stream
    }

    private func stop(_ id: VisualID, surface: SurfaceID, registration: UUID) {
        guard listeners[id]?[surface]?.id == registration else { return }
        listeners[id]?[surface] = nil
        if listeners[id]?.isEmpty == true {
            listeners[id] = nil
            lastVisible[id] = nil
            discardUnobservedChange(id)
        }
        trim()
    }

    func changed(_ id: VisualID, revision: Int) {
        guard connected else { return }
        let minimum = max(pendingChanges[id] ?? 0, revision)
        if (cache[id]?.revision ?? -1) >= minimum {
            pendingChanges[id] = nil
            return
        }
        guard listeners[id] != nil || pending[id] != nil || writing[id] != nil || reads[id] != nil else {
            dropCached(id)
            pendingChanges[id] = nil
            return
        }
        pendingChanges[id] = minimum
        guard writing[id] == nil, changeReads[id] == nil else { return }
        changeReads[id] = Task { await fetchChanges(id) }
    }

    private func fetchChanges(_ id: VisualID) async {
        defer {
            if !Task.isCancelled {
                changeReads[id] = nil
                discardUnobservedChange(id)
            }
        }
        while let minimum = pendingChanges[id], !Task.isCancelled {
            let shared = reads[id] != nil
            let refreshed: Bool
            do {
                _ = try await refresh(id, notify: true, atLeast: minimum)
                refreshed = true
            } catch {
                refreshed = false
            }
            if Task.isCancelled { return }
            if (cache[id]?.revision ?? -1) >= (pendingChanges[id] ?? 0) {
                pendingChanges[id] = nil
                return
            }
            if !refreshed, !shared, pendingChanges[id] == minimum { return }
        }
    }

    private func discardUnobservedChange(_ id: VisualID) {
        guard listeners[id] == nil, pending[id] == nil, writing[id] == nil, reads[id] == nil,
              let minimum = pendingChanges.removeValue(forKey: id) else { return }
        if (cache[id]?.revision ?? -1) < minimum { dropCached(id) }
    }

    func connectionLost() {
        generation &+= 1
        connected = false
        let active = Set(cache.keys).union(pending.keys).union(writing.keys).union(reads.keys).union(changeReads.keys).union(pendingChanges.keys)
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
        let active = Set(cache.keys).union(listeners.keys).union(pending.keys).union(writing.keys).union(reads.keys).union(changeReads.keys).union(pendingChanges.keys)
        for id in active where id.conversation == conversation {
            listeners.removeValue(forKey: id)?.values.forEach { $0.continuation.finish() }
            lastVisible[id] = nil
            invalidate(id)
        }
    }

    private func invalidate(_ id: VisualID) {
        changeReads.removeValue(forKey: id)?.cancel()
        reads.removeValue(forKey: id)?.cancel()
        timers.removeValue(forKey: id)?.cancel()
        flushes.removeValue(forKey: id)?.cancel()
        for batch in [pending.removeValue(forKey: id), writing.removeValue(forKey: id)].compactMap({ $0 }) {
            for waiter in batch.waiters {
                waiter.yield(.failure(.unavailable))
                waiter.finish()
            }
        }
        dropCached(id)
        pendingChanges[id] = nil
    }

    private func dropCached(_ id: VisualID) {
        cache[id] = nil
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
        case .success(let next) where next.revision >= max(minimum, notify ? pendingChanges[id] ?? 0 : 0):
            state = next
        case .success, .failure: throw .unavailable
        }
        if cache[id].map({ $0.revision < state.revision }) ?? true { store(state, for: id) }
        let value = visible(id, base: cache[id] ?? state)
        if notify { publish(value, for: id, excluding: pending[id]?.origin) }
        else if lastVisible[id] == nil, listeners[id] != nil { lastVisible[id] = cache[id] ?? state }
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
        for (surface, continuation) in live where surface != origin { continuation.continuation.yield(state) }
    }
}

struct VisualStateChange: Decodable, Sendable {
    let threadId: String
    let title: String
    let revision: Int
}
