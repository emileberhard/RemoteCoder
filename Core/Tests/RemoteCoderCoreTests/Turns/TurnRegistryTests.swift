import Foundation
import Testing

@testable import RemoteCoderCore

@MainActor
struct TurnRegistryTests {
    private typealias Fixture = ActiveTurnsFixture
    private static let conversation = UUID(uuid: (1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private func jobID(_ thread: String, _ turn: String) -> String {
        GatewayNotificationRouting.jobID(threadID: thread, turnID: turn)
    }

    private func apply(
        _ registry: TurnRegistry,
        _ snapshot: CodexGatewayDaemon.ActiveTurnsResponse,
        at now: Date
    ) -> SnapshotOutcome {
        registry.apply(snapshot, observedAt: now)
    }

    @Test func anOrphanJobRetiresOnlyAfterStayingMissingForTheConfirmationWindow() {
        let thread = Fixture.codexThread
        let registry = TurnRegistry()
        _ = registry.adopt(threadID: thread, turnID: "turn-1")
        _ = registry.acceptDispatch(.init(threadID: thread, turnID: "2"), conversationID: Self.conversation)
        _ = registry.complete(threadID: thread, turnID: "turn-2")
        #expect(registry.runningTurns.isEmpty)
        #expect(registry.busyThreadIDs == [thread])

        _ = apply(registry, Fixture.snapshot(), at: Fixture.observed)
        _ = apply(registry, Fixture.snapshot(), at: Fixture.confirmed.addingTimeInterval(-0.001))
        #expect(registry.busyThreadIDs == [thread])

        let outcome = apply(registry, Fixture.snapshot(), at: Fixture.confirmed)

        #expect(registry.busyThreadIDs.isEmpty)
        #expect(registry.jobCount == 0)
        #expect(outcome.retired == [
            RetiredThread(threadID: thread, jobIDs: ["gw-\(thread)-1"], clearsActiveTurn: false),
        ])
        #expect(registry.adopt(threadID: thread, turnID: "turn_1") == .ignored)
        #expect(outcome.change == TurnRegistryChange(countBefore: 1, countAfter: 0))
    }

    @Test func unknownCoverageNeverRetiresAndNeverAccumulatesConfirmations() {
        let codex = Fixture.codexThread
        let claude = Fixture.claudeThread
        let registry = TurnRegistry()
        _ = registry.adopt(threadID: codex, turnID: "1")
        _ = registry.adopt(threadID: claude, turnID: "1")

        let blind = Fixture.snapshot(codexCovered: false)
        _ = apply(registry, blind, at: Fixture.observed)
        _ = apply(registry, blind, at: Fixture.confirmed)
        #expect(registry.busyThreadIDs == [codex])

        let covered = Fixture.confirmed.addingTimeInterval(10)
        _ = apply(registry, Fixture.snapshot(), at: covered)
        #expect(registry.busyThreadIDs == [codex])
        _ = apply(registry, Fixture.snapshot(), at: covered.addingTimeInterval(TurnRegistry.confirmationWindow))
        #expect(registry.busyThreadIDs.isEmpty)
    }

    @Test func aServerReportedTurnIsNeverRetired() {
        let thread = Fixture.codexThread
        let registry = TurnRegistry()
        let active = Fixture.snapshot(active: [Fixture.turn(thread: thread, id: "1", startedAt: nil)])

        for second in 0..<4 {
            _ = apply(registry, active, at: Fixture.observed.addingTimeInterval(Double(second)))
        }

        #expect(registry.busyThreadIDs == [thread])
        #expect(registry.jobCount == 1)
        #expect(registry.turn(forThread: thread)?.jobID == jobID(thread, "1"))
    }

    @Test func retiringAnOlderTurnLeavesTheNewerActiveTurnTracked() {
        let thread = Fixture.codexThread
        let other = Fixture.claudeThread
        let registry = TurnRegistry()
        _ = apply(registry, Fixture.snapshot(active: [Fixture.turn(thread: thread, id: "1")]), at: Fixture.observed)
        _ = apply(registry, Fixture.snapshot(active: [
            Fixture.turn(thread: thread, id: "turn-2"), Fixture.turn(thread: other, id: "9"),
        ]), at: Fixture.observed)
        #expect(registry.jobCount == 2)

        _ = registry.retire(.init(threadID: thread, turnID: "1"))

        #expect(registry.runningTurns == [
            RunningTurn(threadID: thread, turnID: "turn-2"), RunningTurn(threadID: other, turnID: "9"),
        ])
        #expect(registry.trackedThreadIDs == [thread, other])
        #expect(registry.busyThreadIDs == [thread, other])
        #expect(registry.jobCount == 2)
    }

    @Test func aLateNotificationCannotReviveARetiredTurnButANewTurnStillOpens() {
        let thread = Fixture.codexThread
        let registry = TurnRegistry()
        _ = apply(registry, Fixture.snapshot(active: [Fixture.turn(thread: thread, id: "1")]), at: Fixture.observed)
        #expect(registry.retire(.init(threadID: thread, turnID: "1"))
            == TurnRegistryChange(countBefore: 1, countAfter: 0))
        #expect(registry.turn(forThread: thread) == nil)
        #expect(registry.busyThreadIDs.isEmpty)

        #expect(registry.adopt(threadID: thread, turnID: "turn-1") == .ignored)
        #expect(registry.busyThreadIDs.isEmpty)
        let late = apply(registry, Fixture.snapshot(active: [Fixture.turn(thread: thread, id: "1")]), at: Fixture.observed)
        #expect(late.snapshot.activeTurns.isEmpty)
        #expect(registry.busyThreadIDs.isEmpty)

        let adoption = registry.adopt(threadID: thread, turnID: "turn-2")
        #expect(adoption == .adopted(TurnRegistryChange(countBefore: 0, countAfter: 1)))
        #expect(registry.busyThreadIDs == [thread])
        #expect(registry.jobCount == 1)
        #expect(registry.turn(forThread: thread)?.jobID == jobID(thread, "2"))
    }

    @Test func adoptingTheTrackedTurnAgainChangesNothingButForgetsAMissingObservation() {
        let thread = Fixture.codexThread
        let registry = TurnRegistry()
        #expect(registry.adopt(threadID: thread, turnID: "turn-3")
            == .adopted(TurnRegistryChange(countBefore: 0, countAfter: 1)))
        #expect(apply(registry, Fixture.snapshot(), at: Fixture.observed).needsConfirmation)

        #expect(registry.adopt(threadID: thread, turnID: "3") == .unchanged)

        #expect(apply(registry, Fixture.snapshot(), at: Fixture.confirmed).needsConfirmation)
    }

    @Test func aReplayBatchOfSixtyFourCompletionsKeepsEveryTurnTombstoned() {
        let thread = Fixture.claudeThread
        let registry = TurnRegistry()

        for turn in 1...64 {
            #expect(registry.complete(threadID: thread, turnID: "turn-\(turn)") != nil)
        }
        for turn in 1...64 {
            #expect(registry.complete(threadID: thread, turnID: "turn-\(turn)") == nil)
        }
        for turn in 1...64 {
            #expect(registry.adopt(threadID: thread, turnID: "turn-\(turn)") == .ignored)
        }

        #expect(registry.jobCount == 0)
        #expect(registry.busyThreadIDs.isEmpty)

        _ = registry.complete(threadID: thread, turnID: "turn-65")
        #expect(!registry.hasCompleted(threadID: thread, turnID: "turn-1"))
        #expect(registry.hasCompleted(threadID: thread, turnID: "turn-2"))
        #expect(registry.hasCompleted(threadID: thread, turnID: "turn-65"))
        #expect(!registry.hasCompleted(threadID: Fixture.codexThread, turnID: "turn-2"))
    }

    @Test func aCompletionClearsOnlyTheTurnItNamed() {
        let thread = Fixture.codexThread
        let registry = TurnRegistry()
        _ = apply(registry, Fixture.snapshot(active: [Fixture.turn(thread: thread, id: "2")]), at: Fixture.observed)

        let completion = registry.complete(threadID: thread, turnID: "turn-1")

        #expect(completion == TurnRegistryChange(countBefore: 1, countAfter: 1))
        #expect(registry.turn(forThread: thread)?.turnID == "2")
        #expect(registry.busyThreadIDs == [thread])

        #expect(registry.complete(threadID: thread, turnID: "turn-2") == TurnRegistryChange(countBefore: 1, countAfter: 0))
        #expect(registry.isIdle)
    }

    @Test func aDispatchIsPendingUntilItsLockIsReleasedThenTheAcceptedTurnRetires() {
        let thread = Fixture.codexThread
        let registry = TurnRegistry()
        let turn = RunningTurn(threadID: thread, turnID: "1")
        _ = registry.lock(conversationID: Self.conversation, threadID: thread)
        _ = registry.acceptDispatch(turn, conversationID: Self.conversation)

        let locked = apply(registry, Fixture.snapshot(), at: Fixture.observed)
        #expect(!locked.needsConfirmation && locked.retired.isEmpty)

        _ = registry.unlock(conversationID: Self.conversation, threadID: thread)
        _ = apply(registry, Fixture.snapshot(), at: Fixture.observed)
        let outcome = apply(registry, Fixture.snapshot(), at: Fixture.confirmed)

        #expect(outcome.retired == [RetiredThread(threadID: thread, jobIDs: [turn.jobID], clearsActiveTurn: true)])
        #expect(registry.dispatchedTurn(id: turn.jobID) == nil)
    }

    @Test func finishingADispatchedTurnForgetsOnlyThatTurnAndIgnoresALateAcknowledgement() {
        let thread = Fixture.codexThread
        let registry = TurnRegistry()
        let turn = RunningTurn(threadID: thread, turnID: "turn-1")
        _ = registry.acceptDispatch(turn, conversationID: Self.conversation)
        _ = registry.complete(threadID: thread, turnID: "other")
        #expect(registry.dispatchedTurn(id: turn.jobID)
            == DispatchedTurn(conversationID: Self.conversation, threadID: thread))

        _ = registry.complete(threadID: thread, turnID: "1")
        #expect(registry.acceptDispatch(turn, conversationID: Self.conversation) == nil)
        #expect(registry.dispatchedTurns.isEmpty)
        #expect(registry.isIdle)
    }

    @Test func theOpenConversationWithATrackedTurnIsRetiredAfterTheWindow() {
        let thread = Fixture.codexThread
        let registry = TurnRegistry()
        _ = apply(registry, Fixture.snapshot(active: [Fixture.turn(thread: thread, id: "1")]), at: Fixture.observed)
        _ = registry.acceptDispatch(.init(threadID: thread, turnID: "2"), conversationID: Self.conversation)

        #expect(apply(registry, Fixture.snapshot(), at: Fixture.observed).needsConfirmation)
        let outcome = apply(registry, Fixture.snapshot(), at: Fixture.confirmed)

        #expect(outcome.retired == [
            RetiredThread(threadID: thread, jobIDs: [jobID(thread, "1"), jobID(thread, "2")], clearsActiveTurn: true)
        ])
        #expect(registry.turn(forThread: thread) == nil)
        #expect(registry.jobCount == 0)
        #expect(registry.busyThreadIDs.isEmpty)
    }

    @Test func busyMeansAnyOfTheTrackedTurnTheJobsOrAnInflightDispatch() {
        let registry = TurnRegistry()
        let thread = Fixture.codexThread
        let other = Fixture.claudeThread
        #expect(!registry.isBusy(conversationID: Self.conversation, threadID: thread))

        _ = registry.lock(conversationID: Self.conversation, threadID: nil)
        #expect(registry.isBusy(conversationID: Self.conversation, threadID: nil))
        _ = registry.unlock(conversationID: Self.conversation, threadID: nil)
        #expect(registry.isIdle)

        _ = registry.lock(conversationID: UUID(), threadID: thread)
        #expect(registry.isBusy(conversationID: Self.conversation, threadID: thread))
        #expect(!registry.isBusy(conversationID: Self.conversation, threadID: other))

        _ = apply(registry, Fixture.snapshot(active: [Fixture.turn(thread: other, id: "1")]), at: Fixture.observed)
        #expect(registry.isBusy(conversationID: Self.conversation, threadID: other))
        #expect(registry.busyThreadIDs == [thread, other])
    }

    @Test func nestedLocksReleaseOnlyWhenTheLastOneDoes() {
        let registry = TurnRegistry()
        let thread = Fixture.codexThread
        _ = registry.lock(conversationID: Self.conversation, threadID: thread)
        _ = registry.lock(conversationID: Self.conversation, threadID: thread)

        _ = registry.unlock(conversationID: Self.conversation, threadID: thread)
        #expect(registry.busyThreadIDs == [thread])
        #expect(!registry.isIdle)

        let change = registry.unlock(conversationID: Self.conversation, threadID: thread)
        #expect(registry.isIdle)
        #expect(change == TurnRegistryChange(countBefore: 1, countAfter: 0))

        _ = registry.unlock(conversationID: Self.conversation, threadID: thread)
        #expect(registry.isIdle)
    }

    @Test(arguments: [nil, CodexGatewayDaemon.ActiveTurnsResponse.OwnersCoverage.complete])
    func unavailableOwnershipRetainsGroupingUntilAnAuthoritativeRead(
        finalCoverage: CodexGatewayDaemon.ActiveTurnsResponse.OwnersCoverage?
    ) {
        let owner = Fixture.codexThread
        let child = Fixture.claudeThread
        let registry = TurnRegistry()
        let turns = [Fixture.turn(thread: owner, id: "1"), Fixture.turn(thread: child, id: "2")]
        _ = apply(registry, Fixture.snapshot(active: turns, agentOwners: [child: owner]), at: Fixture.observed)

        var unavailable = Fixture.snapshot(active: turns)
        unavailable.agentOwnersCoverage = .unavailable
        let outcome = registry.apply(unavailable, observedAt: Fixture.observed)

        #expect(registry.owner(ofThread: child) == owner)
        #expect(registry.liveActivityTaskCount == 1)
        #expect(outcome.snapshot.agentOwners == [child: owner])
        #expect(ConversationActivity(snapshot: outcome.snapshot).childThreadIDs(of: owner) == [child])

        var authoritative = Fixture.snapshot(active: turns)
        authoritative.agentOwnersCoverage = finalCoverage
        _ = apply(registry, authoritative, at: Fixture.observed)

        #expect(registry.owner(ofThread: child) == child)
        #expect(registry.liveActivityTaskCount == 2)
    }

    @Test func theTaskCountIsTheLargestOfBusyThreadsAndInflightDispatches() {
        let registry = TurnRegistry()
        _ = registry.lock(conversationID: UUID(), threadID: nil)
        _ = registry.lock(conversationID: UUID(), threadID: nil)
        _ = registry.adopt(threadID: Fixture.codexThread, turnID: "1")
        #expect(registry.liveActivityTaskCount == 2)

        _ = registry.adopt(threadID: Fixture.claudeThread, turnID: "1")
        _ = registry.adopt(threadID: "third", turnID: "1")
        #expect(registry.liveActivityTaskCount == 3)
    }

    @Test(arguments: [
        (CodexGatewayDaemon.ActivityState.idle, CodexGatewayDaemon.ActivityState.idle, false),
        (.unknown, .unknown, false), (.working, .working, true), (.waiting, .working, true),
    ])
    func retainedOwnershipUsesTheChildsCurrentActivityDuringDiscoveryFailure(
        childState: CodexGatewayDaemon.ActivityState,
        parentState: CodexGatewayDaemon.ActivityState,
        parentIsKnownActive: Bool
    ) {
        let parent = Fixture.codexThread
        let child = Fixture.claudeThread
        let registry = TurnRegistry()
        _ = apply(registry, Fixture.snapshot(active: [Fixture.turn(thread: child, id: "1")],
            agentOwners: [child: parent]), at: Fixture.observed)
        _ = registry.complete(threadID: child, turnID: "1")
        let reported = CodexGatewayDaemon.ActiveTurnsResponse(
            epoch: "epoch", revision: 2, activeTurns: [], coverage: .init(codex: true, claude: true),
            externalActivity: .init(sessions: [
                .init(threadId: "claude_unclassified", state: .unknown, owner: nil),
            ] + (childState == .idle ? [] : [.init(threadId: child, state: childState, owner: nil)]),
                claudeAvailable: true, codexAvailable: true),
            agentOwners: [:], agentOwnersCoverage: .unavailable
        )
        let activity = ConversationActivity(snapshot: registry.apply(reported, observedAt: Fixture.observed).snapshot)

        #expect(activity.childThreadIDs(of: parent) == [child])
        #expect(activity.state(for: parent) == parentState)
        #expect(activity.knownActiveThreadIDs.contains(parent) == parentIsKnownActive)
    }

    @Test func aColdClientUsesPositiveOwnershipEvenWhenDiscoveryIsIncomplete() {
        let parent = Fixture.codexThread
        let child = Fixture.claudeThread
        let registry = TurnRegistry()
        var reported = Fixture.snapshot(active: [
            Fixture.turn(thread: parent, id: "1"), Fixture.turn(thread: child, id: "2"),
        ], agentOwners: [child: parent])
        reported.agentOwnersCoverage = .unavailable
        let outcome = registry.apply(reported, observedAt: Fixture.observed)

        #expect(registry.owner(ofThread: child) == parent)
        #expect(registry.liveActivityTaskCount == 1)
        #expect(ConversationActivity(snapshot: outcome.snapshot).childThreadIDs(of: parent) == [child])
    }

    @Test func aSteerIsCountedUntilItsLastAcknowledgement() {
        let registry = TurnRegistry()
        let thread = Fixture.codexThread
        registry.beginSteer(threadID: thread)
        registry.beginSteer(threadID: thread)

        registry.endSteer(threadID: thread)
        #expect(registry.isSteering(threadID: thread))
        registry.endSteer(threadID: thread)
        #expect(!registry.isSteering(threadID: thread))
    }

    @Test func aReplayOfAnActiveTurnIsClaimedOnceUntilItIsReleasedOrCompleted() {
        let thread = Fixture.claudeThread
        let registry = TurnRegistry()
        let job = jobID(thread, "1")

        #expect(registry.claimReplay(jobID: job))
        #expect(!registry.claimReplay(jobID: job))
        registry.releaseReplay(jobID: job)
        #expect(registry.claimReplay(jobID: job))

        _ = registry.complete(threadID: thread, turnID: "1")
        #expect(registry.claimReplay(jobID: job))
    }

    @Test func removingEverythingKeepsTheTombstonesAndTheInflightLocks() {
        let thread = Fixture.codexThread
        let registry = TurnRegistry()
        _ = registry.complete(threadID: thread, turnID: "1")
        _ = registry.lock(conversationID: Self.conversation, threadID: thread)
        _ = apply(registry, Fixture.snapshot(active: [Fixture.turn(thread: thread, id: "2")]), at: Fixture.observed)

        let change = registry.removeAll()

        #expect(registry.turn(forThread: thread) == nil)
        #expect(registry.jobCount == 0)
        #expect(registry.hasCompleted(threadID: thread, turnID: "turn-1"))
        #expect(registry.busyThreadIDs == [thread])
        #expect(change == TurnRegistryChange(countBefore: 1, countAfter: 1))
    }
}
