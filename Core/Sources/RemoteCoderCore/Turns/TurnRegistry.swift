import Foundation
import Observation

struct RunningTurn: Hashable, Sendable {
    let threadID: String
    let turnID: String

    var jobID: String { GatewayNotificationRouting.jobID(threadID: threadID, turnID: turnID) }

    var normalized: Self {
        Self(threadID: threadID, turnID: GatewayNotificationRouting.normalizeTurnID(turnID))
    }
}

struct DispatchedTurn: Equatable, Sendable {
    let conversationID: UUID
    let threadID: String
}

struct TurnRegistryChange: Equatable, Sendable {
    let countBefore: Int
    let countAfter: Int
}

enum TurnAdoption: Equatable, Sendable {
    case ignored
    case unchanged
    case adopted(TurnRegistryChange)
}

struct RetiredThread: Equatable, Sendable {
    let threadID: String
    let jobIDs: [String]
    let clearsActiveTurn: Bool
}

struct SnapshotOutcome: Sendable {
    let snapshot: CodexGatewayDaemon.ActiveTurnsResponse
    let retired: [RetiredThread]
    let needsConfirmation: Bool
    let change: TurnRegistryChange
}

@MainActor @Observable
final class TurnRegistry {
    nonisolated static let confirmationWindow: TimeInterval = 1

    private var turnsByThreadID: [String: RunningTurn] = [:]
    private var displacedByJobID: [String: RunningTurn] = [:]
    private var inflightCountsByConversationID: [UUID: Int] = [:]
    private var inflightCountsByThreadID: [String: Int] = [:]
    private var steerCountsByThreadID: [String: Int] = [:]
    @ObservationIgnored private var dispatchedTurnsByJobID: [String: DispatchedTurn] = [:]
    @ObservationIgnored private var tombstones = CompletedTurnTombstones()
    @ObservationIgnored private var replayedJobIDs: Set<String> = []
    @ObservationIgnored private var missingSinceByThreadID: [String: Date] = [:]
    @ObservationIgnored private var ownersByThreadID: [String: String] = [:]

    var trackedThreadIDs: Set<String> { Set(turnsByThreadID.keys) }
    var trackedTurnCount: Int { turnsByThreadID.count }

    var runningTurns: Set<RunningTurn> { Set(turnsByThreadID.values) }
    var jobCount: Int { turnsByThreadID.count + displacedByJobID.count }

    private var processingThreadIDs: Set<String> {
        trackedThreadIDs.union(displacedByJobID.values.map(\.threadID))
    }

    var busyThreadIDs: Set<String> { processingThreadIDs.union(inflightCountsByThreadID.keys) }

    var liveActivityTaskCount: Int {
        max(Set(processingThreadIDs.map(owner(ofThread:))).count,
            inflightCountsByConversationID.count, inflightCountsByThreadID.count)
    }

    var isIdle: Bool { liveActivityTaskCount == 0 }

    func owner(ofThread threadID: String) -> String {
        ownersByThreadID[threadID] ?? threadID
    }

    func turn(forThread threadID: String) -> RunningTurn? {
        turnsByThreadID[threadID]
    }

    var dispatchedTurns: [DispatchedTurn] { Array(dispatchedTurnsByJobID.values) }

    func dispatchedTurn(id jobID: String) -> DispatchedTurn? {
        dispatchedTurnsByJobID[jobID]
    }

    func hasCompleted(threadID: String, turnID: String) -> Bool {
        tombstones.contains(threadID: threadID, normalizedTurnID: GatewayNotificationRouting.normalizeTurnID(turnID))
    }

    func isBusy(conversationID: UUID, threadID: String?) -> Bool {
        inflightCountsByConversationID[conversationID] != nil
            || threadID.map { inflightCountsByThreadID[$0] != nil || turnsByThreadID[$0] != nil } == true
    }

    func isSteering(threadID: String) -> Bool {
        steerCountsByThreadID[threadID] != nil
    }

    func acceptDispatch(_ turn: RunningTurn, conversationID: UUID) -> TurnRegistryChange? {
        guard !hasCompleted(threadID: turn.threadID, turnID: turn.turnID) else { return nil }
        return measuring {
            if let previous = turnsByThreadID[turn.threadID], previous.jobID != turn.jobID {
                displacedByJobID[previous.jobID] = previous
            }
            dispatchedTurnsByJobID[turn.jobID] = DispatchedTurn(conversationID: conversationID, threadID: turn.threadID)
            track(turn)
        }
    }

    private func track(_ turn: RunningTurn) {
        if !displacedByJobID.isEmpty { displacedByJobID[turn.jobID] = nil }
        turnsByThreadID[turn.threadID] = turn
    }

    func endAllDispatched() {
        dispatchedTurnsByJobID.removeAll()
    }

    func adopt(threadID: String, turnID: String) -> TurnAdoption {
        guard !hasCompleted(threadID: threadID, turnID: turnID) else { return .ignored }
        missingSinceByThreadID[threadID] = nil
        let turn = RunningTurn(threadID: threadID, turnID: turnID)
        guard turnsByThreadID[threadID]?.normalized != turn.normalized else { return .unchanged }
        return .adopted(measuring { track(turn) })
    }

    func complete(threadID: String, turnID: String) -> TurnRegistryChange? {
        guard !hasCompleted(threadID: threadID, turnID: turnID) else { return nil }
        let turn = RunningTurn(threadID: threadID, turnID: turnID)
        replayedJobIDs.remove(turn.jobID)
        missingSinceByThreadID[threadID] = nil
        return retire(turn)
    }

    func retire(_ turn: RunningTurn) -> TurnRegistryChange {
        measuring { retireInPlace(turn) }
    }

    func apply(
        _ reported: CodexGatewayDaemon.ActiveTurnsResponse,
        observedAt now: Date
    ) -> SnapshotOutcome {
        let before = liveActivityTaskCount
        let snapshot = CodexGatewayDaemon.ActiveTurnsResponse(
            epoch: reported.epoch,
            revision: reported.revision,
            activeTurns: reported.activeTurns.filter { !hasCompleted(threadID: $0.threadId, turnID: $0.turnId) },
            coverage: reported.coverage,
            externalActivity: reported.externalActivity,
            agentOwners: reported.agentOwnersCoverage == .unavailable
                ? ownersByThreadID.merging(reported.agentOwners) { _, incoming in incoming }
                : reported.agentOwners,
            agentOwnersCoverage: reported.agentOwnersCoverage
        )
        ownersByThreadID = snapshot.agentOwners
        for entry in snapshot.activeTurns {
            missingSinceByThreadID[entry.threadId] = nil
            let turn = RunningTurn(threadID: entry.threadId, turnID: entry.turnId)
            if turnsByThreadID[entry.threadId] != turn { track(turn) }
        }

        let displaced = Dictionary(grouping: displacedByJobID.values, by: \.threadID)
        let missing = trackedThreadIDs.union(displaced.keys).subtracting(snapshot.activeTurns.map(\.threadId))
        var retired: [RetiredThread] = []
        var needsConfirmation = false
        for threadID in missing.sorted() {
            // Unknown coverage is not proof of inactivity.
            // Protects the window where `turn/start` has not returned.
            guard snapshot.canConfirmInactivity(for: threadID), inflightCountsByThreadID[threadID] == nil else {
                missingSinceByThreadID[threadID] = nil
                continue
            }
            let since = missingSinceByThreadID[threadID] ?? now
            guard now.timeIntervalSince(since) >= Self.confirmationWindow else {
                missingSinceByThreadID[threadID] = since
                needsConfirmation = true
                continue
            }
            missingSinceByThreadID[threadID] = nil
            let active = turnsByThreadID[threadID]
            var turns = displaced[threadID] ?? []
            if let active { turns.append(active) }
            turns.sort { $0.jobID < $1.jobID }
            retired.append(RetiredThread(threadID: threadID, jobIDs: turns.map(\.jobID), clearsActiveTurn: active != nil))
            for turn in turns { retireInPlace(turn) }
        }
        return SnapshotOutcome(
            snapshot: snapshot, retired: retired, needsConfirmation: needsConfirmation,
            change: TurnRegistryChange(countBefore: before, countAfter: liveActivityTaskCount)
        )
    }

    func clearAllMissing() {
        missingSinceByThreadID.removeAll()
    }

    func claimReplay(jobID: String) -> Bool {
        replayedJobIDs.insert(jobID).inserted
    }

    func releaseReplay(jobID: String) {
        replayedJobIDs.remove(jobID)
    }

    func lock(conversationID: UUID, threadID: String?) -> TurnRegistryChange {
        measuring {
            inflightCountsByConversationID[conversationID, default: 0] += 1
            if let threadID { inflightCountsByThreadID[threadID, default: 0] += 1 }
        }
    }

    func lockThread(_ threadID: String) -> TurnRegistryChange {
        measuring { inflightCountsByThreadID[threadID, default: 0] += 1 }
    }

    func unlock(conversationID: UUID, threadID: String?) -> TurnRegistryChange {
        measuring {
            Self.decrement(&inflightCountsByConversationID, key: conversationID)
            if let threadID { Self.decrement(&inflightCountsByThreadID, key: threadID) }
        }
    }

    func beginSteer(threadID: String) {
        steerCountsByThreadID[threadID, default: 0] += 1
    }

    func endSteer(threadID: String) {
        Self.decrement(&steerCountsByThreadID, key: threadID)
    }

    func removeAll() -> TurnRegistryChange {
        measuring {
            turnsByThreadID.removeAll()
            displacedByJobID.removeAll()
            dispatchedTurnsByJobID.removeAll()
            replayedJobIDs.removeAll()
            missingSinceByThreadID.removeAll()
        }
    }

    private func measuring(_ mutation: () -> Void) -> TurnRegistryChange {
        let before = liveActivityTaskCount
        mutation()
        return TurnRegistryChange(countBefore: before, countAfter: liveActivityTaskCount)
    }

    private func retireInPlace(_ turn: RunningTurn) {
        let jobID = turn.jobID
        tombstones.record(threadID: turn.threadID, normalizedTurnID: turn.normalized.turnID)
        if turnsByThreadID[turn.threadID]?.jobID == jobID {
            turnsByThreadID[turn.threadID] = nil
            missingSinceByThreadID[turn.threadID] = nil
        }
        dispatchedTurnsByJobID[jobID] = nil
        if !displacedByJobID.isEmpty { displacedByJobID[jobID] = nil }
    }

    private static func decrement<Key: Hashable>(_ counts: inout [Key: Int], key: Key) {
        guard let current = counts[key] else { return }
        if current > 1 { counts[key] = current - 1 } else { counts[key] = nil }
    }
}

/// Per-thread record of turns whose completion the app already applied, so a
/// late or replayed notification cannot re-register a retired job. A replay
/// batch is ordered and may contain more than eight completions for one Claude
/// thread; retaining 64 prevents eviction inside that batch from reopening an
/// older turn on the next replay. Turn ids are stored normalized (see
/// `GatewayNotificationRouting.normalizeTurnID`).
struct CompletedTurnTombstones: Equatable, Sendable {
    private var idsByThreadID: [String: [String]] = [:]
    private static let limitPerThread = 64

    mutating func record(threadID: String, normalizedTurnID: String) {
        var ids = idsByThreadID[threadID, default: []]
        ids.removeAll { $0 == normalizedTurnID }
        ids.append(normalizedTurnID)
        if ids.count > Self.limitPerThread { ids.removeFirst(ids.count - Self.limitPerThread) }
        idsByThreadID[threadID] = ids
    }

    func contains(threadID: String, normalizedTurnID: String) -> Bool {
        idsByThreadID[threadID]?.contains(normalizedTurnID) == true
    }
}
