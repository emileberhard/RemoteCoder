import Foundation
import Testing
@testable import RemoteCoder

/// Regressions for the history drawer showing "Working" after a session
/// finished. Runtime authority is the daemon's active-turn snapshot; local
/// processing rows and active-turn entries must both yield to it, and a
/// finished turn must never erase a newer turn's state.
struct GatewayBusyStateTests {
    private static let codexThread = "01a087fa-1348-7a93-8881-4b406d7bbc8b"
    private static let claudeThread = "claude_01a087fa-1348-7a93-8881-4b406d7bbc8b"
    private static let observed = Date(timeIntervalSince1970: 1_788_995_200)

    // MARK: - Exact-job retirement

    @MainActor
    @Test func retiringAnOlderTurnLeavesTheNewerActiveTurnSteerable() async throws {
        let thread = Self.codexThread
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)

        // A turn starts, then a newer turn replaces it on the same thread.
        model.target.reconcileWithDaemonActiveTurns(snapshot(active: [turn(thread: thread, id: "1")]), observedAt: Self.observed)
        model.target.reconcileWithDaemonActiveTurns(snapshot(active: [turn(thread: thread, id: "2")]), observedAt: Self.observed)

        // The first turn's stream now finishes. It must not clear turn 2.
        model.target.retireGatewayJob(
            threadID: thread,
            turnID: "1",
            jobID: jobID(thread: thread, turn: "1")
        )

        model.setActiveSessionID(thread)
        #expect(model.canSteerCurrentConversation)
        #expect(model.target.historyBusySessionIDs == [thread])
        #expect(model.target.turns.jobs.map(\.id) == [jobID(thread: thread, turn: "2")])
    }

    // MARK: - Replay cannot revive a retired job

    @MainActor
    @Test func aLateNotificationCannotReviveARetiredTurnButANewTurnStillOpens() async throws {
        let thread = Self.codexThread
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        model.target.reconcileWithDaemonActiveTurns(snapshot(active: [turn(thread: thread, id: "1")]), observedAt: Self.observed)
        model.target.retireGatewayJob(
            threadID: thread,
            turnID: "1",
            jobID: jobID(thread: thread, turn: "1")
        )
        #expect(model.target.historyBusySessionIDs.isEmpty)

        // Replayed history for the turn we just retired.
        await applyItemStarted(model, thread: thread, turn: "turn-1")
        #expect(model.target.historyBusySessionIDs.isEmpty)

        // The tombstone is turn-exact: a genuinely new turn still opens.
        await applyItemStarted(model, thread: thread, turn: "turn-2")
        #expect(model.target.historyBusySessionIDs == [thread])
    }

    // MARK: - Over the wire

    @MainActor
    @Test(.timeLimit(.minutes(1))) func aTurnTheGatewayReportsKeepsItsThreadBusyAndSteersOnTheWire() async throws {
        let gateway = try FakeGatewayServer(threadID: Self.claudeThread, model: "opus")
        await gateway.reportActiveTurn("turn-running")
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let workspace = fixture.workspace
        let chat = try #require(workspace.selectedScreen)
        await chat.target.conversationList.record(ConversationHeader(try JSONDecoder().decode(CodexAppServerV2.Thread.self, from: Data(#"""
            {"id":"\#(Self.claudeThread)","preview":"Test","modelProvider":"anthropic","model":"opus","createdAt":0,
             "updatedAt":1,"cwd":"/repo","cliVersion":"test","source":"appServer","status":{"type":"notLoaded"},
             "ephemeral":false,"turns":[]}
            """#.utf8))))
        workspace.selectConversation(at: .init(hostID: fixture.mini.id, threadID: Self.claudeThread))
        await chat.target.prepareIfNeeded()
        try #require(await waitUntil { chat.canSteerCurrentConversation })
        #expect(chat.target.historyBusySessionIDs.contains(Self.claudeThread))

        #expect(await chat.prepareDraft())
        chat.input = "Keep going"
        #expect(await workspace.send(from: chat))

        #expect(await waitUntil { await gateway.steers == [.init(threadID: Self.claudeThread, text: "Keep going")] })
        let steer = try #require(await gateway.requests("turn/steer").first?.objectValue)
        #expect(steer["expectedTurnId"]?.stringValue == "turn-running")
        #expect(await gateway.turnStarts.isEmpty)
    }

    // MARK: - Pushed snapshots

    @MainActor
    @Test func anOlderSnapshotCannotReplaceANewerOne() async throws {
        let thread = Self.codexThread
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)

        model.target.applyActivity(snapshot(revision: 5), observedAt: .now)
        model.target.applyActivity(snapshot(revision: 4, active: [turn(thread: thread, id: "1")]), observedAt: .now)
        #expect(model.target.historyBusySessionIDs.isEmpty)

        model.target.applyActivity(snapshot(revision: 6, active: [turn(thread: thread, id: "1")]), observedAt: .now)
        #expect(model.target.historyBusySessionIDs == [thread])
    }

    // MARK: - Helpers

    private func jobID(thread: String, turn: String) -> String {
        GatewayNotificationRouting.jobID(threadID: thread, turnID: turn)
    }

    private func turn(thread: String, id: String) -> CodexGatewayDaemon.ActiveTurn {
        CodexGatewayDaemon.ActiveTurn(
            threadId: thread,
            turnId: id,
            startedAtUnixSeconds: 1_788_995_000,
            startedAtSequence: nil,
            promptPreview: "hey! u know the ai inspo meeting",
            cwd: "/Users/developer/RemoteCoder"
        )
    }

    private func snapshot(
        revision: UInt64 = 1,
        active: [CodexGatewayDaemon.ActiveTurn] = [],
        codexCovered: Bool = true
    ) -> CodexGatewayDaemon.ActiveTurnsResponse {
        CodexGatewayDaemon.ActiveTurnsResponse(
            epoch: "epoch",
            revision: revision,
            activeTurns: active,
            coverage: .init(codex: codexCovered, claude: true),
            externalActivity: .init(sessions: [], claudeAvailable: true, codexAvailable: true),
            agentOwners: [:]
        )
    }

    @MainActor
    private func applyItemStarted(_ model: ChatScreenModel, thread: String, turn: String) async {
        let note = GatewayEventFixture.notification(
            method: "item/started",
            params: .object([
                "threadId": .string(thread),
                "turnId": .string(turn),
            ])
        )
        guard let event = GatewayNotificationRouting.route(note) else {
            Issue.record("item/started did not route")
            return
        }
        await model.target.apply(gatewayEvent: event)
    }
}
