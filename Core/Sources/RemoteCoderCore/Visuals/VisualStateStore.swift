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

    static let maximumVisuals = 64
    private let read: Reader
    private let write: Writer
    private var cache: [VisualID: VisualState] = [:]
    private var recent: [VisualID] = []
    private var listeners: [VisualID: [SurfaceID: AsyncStream<VisualState>.Continuation]] = [:]
    private var lastDelivered: [VisualID: Int] = [:]
    private var writes: [VisualID: Int] = [:]
    private var pendingChanges: [VisualID: Int] = [:]
    private var generation: UInt64 = 0
    private var connected = true

    init(read: @escaping Reader, write: @escaping Writer) {
        self.read = read
        self.write = write
    }

    func load(_ id: VisualID) async throws(VisualStateError) -> VisualState {
        guard connected else { throw .unavailable }
        if let state = cache[id] { remember(id); return state }
        return try await refresh(id)
    }

    func known(_ id: VisualID) -> VisualState? { cache[id] }

    func save(_ json: String, for id: VisualID, from surface: SurfaceID) async throws(VisualStateError) -> VisualState {
        _ = try await load(id)
        let fence = generation
        writes[id, default: 0] += 1
        defer {
            if fence == generation {
                if writes[id] == 1 { writes[id] = nil } else { writes[id, default: 1] -= 1 }
                if writes[id] == nil, let change = pendingChanges.removeValue(forKey: id) {
                    Task { await changed(id, revision: change) }
                }
            }
        }
        let state: VisualState
        do { state = try await write(id, json) } catch { throw .refused(error.localizedDescription) }
        guard fence == generation, connected else { throw .unavailable }
        if cache[id].map({ $0.revision < state.revision }) ?? true {
            store(state, for: id)
            deliver(state, for: id, excluding: surface)
        }
        return state
    }

    func updates(for id: VisualID, to surface: SurfaceID) -> AsyncStream<VisualState> {
        let (stream, continuation) = AsyncStream.makeStream(of: VisualState.self, bufferingPolicy: .bufferingNewest(1))
        listeners[id, default: [:]][surface] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.stop(id, surface: surface) }
        }
        return stream
    }

    private func stop(_ id: VisualID, surface: SurfaceID) {
        listeners[id]?[surface] = nil
        if listeners[id]?.isEmpty == true {
            listeners[id] = nil
            lastDelivered[id] = nil
        }
        trim()
    }

    func changed(_ id: VisualID, revision: Int) async {
        guard connected, revision > (cache[id]?.revision ?? -1) else { return }
        guard listeners[id] != nil else {
            cache[id] = nil
            recent.removeAll { $0 == id }
            return
        }
        if writes[id] != nil {
            pendingChanges[id] = max(pendingChanges[id] ?? 0, revision)
            return
        }
        _ = try? await refresh(id)
    }

    func connectionLost() {
        generation &+= 1
        connected = false
        cache.removeAll()
        recent.removeAll()
        writes.removeAll()
        pendingChanges.removeAll()
    }

    func connectionRestored() async {
        guard !connected else { return }
        connected = true
        let ids = Array(listeners.keys)
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { _ = try? await self.refresh(id) } }
        }
    }

    func forget(_ conversation: ConversationAddress) {
        for id in Set(cache.keys).union(listeners.keys) where id.conversation == conversation {
            listeners.removeValue(forKey: id)?.values.forEach { $0.finish() }
            lastDelivered[id] = nil
            cache[id] = nil
            recent.removeAll { $0 == id }
        }
    }

    private func refresh(_ id: VisualID) async throws(VisualStateError) -> VisualState {
        guard connected else { throw .unavailable }
        let fence = generation
        let state: VisualState
        do { state = try await read(id) } catch { throw .unavailable }
        guard fence == generation, connected else { throw .unavailable }
        if let current = cache[id], current.revision >= state.revision { return current }
        store(state, for: id)
        deliver(state, for: id, excluding: nil)
        return state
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
              let index = recent.firstIndex(where: { listeners[$0] == nil }) {
            cache.removeValue(forKey: recent.remove(at: index))
        }
    }

    private func deliver(_ state: VisualState, for id: VisualID, excluding origin: SurfaceID?) {
        guard let live = listeners[id] else { return }
        let previous = lastDelivered.updateValue(state.revision, forKey: id)
        guard let previous = previous ?? (origin == nil ? nil : -1), previous != state.revision else { return }
        for (surface, continuation) in live where surface != origin { continuation.yield(state) }
    }
}

struct VisualStateChange: Decodable, Sendable {
    let threadId: String
    let title: String
    let revision: Int
}
