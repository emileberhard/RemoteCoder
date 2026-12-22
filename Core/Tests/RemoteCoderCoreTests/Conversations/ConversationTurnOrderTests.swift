import Foundation
import Testing
@testable import RemoteCoderCore

struct ConversationTurnOrderTests: ConversationHistoryFixtures {
    private let turns = [(id: "t1", first: 0, last: 9), (id: "t2", first: 10, last: 19), (id: "t3", first: 20, last: 29)]

    private func start(_ id: String) -> Int { turns.first { $0.id == id }.map { $0.first + 1 } ?? 0 }

    private func turnID(_ ordinal: Int) -> String {
        turns.last { $0.first <= ordinal }?.id ?? "t1"
    }

    private func item(_ ordinal: Int) -> CodexAppServerV2.ThreadItem {
        turns.contains { $0.first == ordinal }
            ? .userMessage(id: "i\(ordinal)", content: [.text(text: "u\(ordinal)", textElements: [])], clientId: nil)
            : .agentMessage(id: "i\(ordinal)", text: "m\(ordinal)")
    }

    private func turnEvent(_ method: String, _ id: String, status: String, startedAt: Int? = nil,
                           switched: Bool = false) throws -> TurnScopedGatewayEvent {
        var turn: [String: JSONValue] = ["id": .string(id), "status": .string(status),
                                         "startedAt": .number(Double(startedAt ?? start(id)))]
        if switched {
            turn["rcSwitch"] = .object(["provider": .string("claude"), "model": .string("opus"), "revision": .number(2),
                                        "coverage": .string("partial")])
        }
        return try GatewayEventFixture.turn(.object(["threadId": .string("thread"), "turn": .object(turn)]), method: method)
    }

    private func replay(_ state: inout ConversationState, _ ordinals: ClosedRange<Int>) throws {
        for ordinal in ordinals {
            let id = turnID(ordinal)
            if turns.contains(where: { $0.first == ordinal }) { state.apply(try turnEvent("turn/started", id, status: "inProgress"), replay: true) }
            state.apply(try GatewayEventFixture.item("item/completed", item: item(ordinal), threadID: "thread", turnID: id,
                ordinal: ordinal, startedAtMs: 1000 * (ordinal + 1), completedAtMs: 1000 * (ordinal + 1) + 500), replay: true)
            if id != "t3", turns.contains(where: { $0.last == ordinal }) {
                state.apply(try turnEvent("turn/completed", id, status: "completed"), replay: true)
            }
        }
    }

    private func tail(_ ordinals: ClosedRange<Int>, switched: Bool = false) -> GatewayHistoryService.ConversationSnapshot {
        .fixture(wire: ordinals.reversed().map {
            .init(turnId: turnID($0), item: item($0), startedAtOrdinal: switched ? nil : Int64($0),
                  startedAtMs: Int64(1000 * ($0 + 1)), isComplete: true)
        }, turns: turns.reversed().map { summary($0.id, status: $0.id == "t3" ? .inProgress : .completed, startedAt: Int64($0.first + 1)) },
           older: "c\(ordinals.lowerBound - 1)")
    }

    private func settledTurn(switched: Bool) throws -> ConversationState {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        let message = ChatMessage(role: .user, text: "Start", date: Date(timeIntervalSince1970: 1))
        state.submit(message)
        state.accepted(message.id, turnID: "t1")
        state.apply(try turnEvent("turn/started", "t1", status: "inProgress", switched: switched))
        for (ordinal, item) in [CodexAppServerV2.ThreadItem.userMessage(id: "u", content: [.text(text: "Start", textElements: [])],
                                                                         clientId: message.id.uuidString),
                                .agentMessage(id: "a", text: "Done")].enumerated() {
            state.apply(try GatewayEventFixture.item("item/completed", item: item, threadID: "thread", turnID: "t1", ordinal: ordinal,
                startedAtMs: 1000 * (ordinal + 1), completedAtMs: 1000 * (ordinal + 1) + 500))
        }
        state.apply(try turnEvent("turn/completed", "t1", status: "completed"))
        return state
    }

    private func reopened(_ checkpoint: ConversationState.Checkpoint) throws -> ConversationState {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        state.restore(try JSONDecoder().decode(ConversationState.Checkpoint.self, from: JSONEncoder().encode(checkpoint)))
        return state
    }

    private func turnRows(_ state: ConversationState) -> [String] {
        ConversationProjection.project(state).items.compactMap {
            switch $0 {
            case .turnOutcome(let outcome): "outcome-\(outcome.turnID)"
            case .harnessSwitch(let marker): "switch-\(marker.turnID)"
            default: nil
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func aSettledTurnOlderThanTheLoadedPageIsNotShown(switched: Bool, shed: Bool) throws {
        let settled = try settledTurn(switched: switched)
        #expect(turnRows(settled) == (switched ? ["switch-t1"] : []))
        var state = try reopened(shed ? settled.checkpoint.localRecords : settled.checkpoint)
        state.merge(tail(20...29, switched: switched))

        #expect(state.order == ["t3"])
        #expect(turnRows(state).isEmpty)
    }

    @Test(arguments: [false, true])
    func aChatSavedWithAnOldTurnLastRecoversWhenOpened(switched: Bool) throws {
        var saved = try settledTurn(switched: switched)
        saved.merge(tail(20...29, switched: switched))
        var emptied = try #require(try settledTurn(switched: switched).turns["t1"])
        emptied.items = [:]
        emptied.order = []
        let checkpoint = saved.checkpoint
        let misordered = ConversationState.Checkpoint(revision: checkpoint.revision, threadID: checkpoint.threadID,
            order: ["t3", "t1"], turns: checkpoint.turns.merging(["t1": emptied]) { _, new in new },
            submissions: checkpoint.submissions, historyWindow: checkpoint.historyWindow)

        var state = try reopened(misordered)
        #expect(turnRows(state).isEmpty)
        #expect(ConversationProjection.project(state).messages.last?.text == "m29")
        state.merge(tail(20...29, switched: switched))
        #expect(state.order == ["t3"])
    }

    @Test(arguments: [false, true])
    func anOlderTurnNeverLandsInsideAnOverlappingPage(switched: Bool) throws {
        var state = try settledTurn(switched: switched)
        state.apply(try turnEvent("turn/started", "t3", status: "inProgress"))
        state.merge(tail(15...29, switched: switched))

        #expect(state.order == ["t2", "t3"])
        #expect(turnRows(state).isEmpty)
    }

    @Test func aTurnThatNeverSaidAnythingKeepsItsPlaceAndClaimsNothing() throws {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        state.merge(tail(10...29))
        state.apply(try turnEvent("turn/started", "silent", status: "inProgress", startedAt: 20), replay: true)
        state.apply(try turnEvent("turn/completed", "silent", status: "completed", startedAt: 20), replay: true)

        #expect(state.order == ["t2", "silent", "t3"])
        #expect(turnRows(state).isEmpty)
    }

    @Test func turnsNewerThanTheLoadedPageStayBelowIt() throws {
        var state = try settledTurn(switched: true)
        state.apply(try turnEvent("turn/started", "t4", status: "inProgress", startedAt: 40))
        let sent = ChatMessage(role: .user, text: "Sent", date: Date(timeIntervalSince1970: 50))
        state.submit(sent)
        let queued = ChatMessage(role: .user, text: "Queued", date: Date(timeIntervalSince1970: 45))
        state.submitToQueue(queued, input: ConversationInput(queued.text))
        state.merge(tail(20...29, switched: true))

        #expect(state.order == ["t3", "t4", ConversationState.localTurnID(sent.id), ConversationState.localTurnID(queued.id)])
    }

    @Test func aRunningTurnWithNoKnownStartStaysBelowADisjointPage() throws {
        var state = try settledTurn(switched: true)
        state.activity(turnID: "t4", active: true)
        state.merge(tail(20...29, switched: true))

        #expect(state.order == ["t3", "t4"])
    }

    @Test func aReplyOutsideTheLoadedPageIsNotReportedMissing() throws {
        let command = CodexAppServerV2.ThreadItem.commandExecution(id: "command", command: "just test", cwd: "/tmp",
            status: .completed, commandActions: [], aggregatedOutput: nil, exitCode: 0, durationMs: 1)
        let answer = CodexAppServerV2.ThreadItem.agentMessage(id: "answer", text: "Done")
        for (first, last) in [(answer, command), (command, answer)] {
            var state = ConversationState(conversationID: UUID(), threadID: "thread")
            state.apply(try turnEvent("turn/started", "t1", status: "inProgress"))
            state.apply(try turnEvent("turn/completed", "t1", status: "completed"))
            state.merge(measured(entries([last], turnID: "t1"), older: "before", placement: .tail, base: nil))
            if last == answer {
                state.merge(measured(entries([first], turnID: "t1"), older: nil, placement: .older("before"), base: state.window))
                #expect(state.window?.newer != nil)
            }
            #expect(ConversationProjection.project(state).messages.isEmpty)
            #expect(turnRows(state).isEmpty)
        }
    }

    @Test func olderTurnsReplayedAfterTheTailNeverFollowTheLiveTurn() throws {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        try replay(&state, 20...29)
        state.merge(tail(15...29))
        try replay(&state, 0...19)

        #expect(state.order == ["t2", "t3"])
        #expect(ConversationProjection.project(state).messages.last?.text == "m29")
    }

    @Test func restoringAMisorderedCheckpointPutsTheLiveTurnLast() throws {
        var saved = ConversationState(conversationID: UUID(), threadID: "thread")
        try replay(&saved, 0...29)
        let checkpoint = saved.checkpoint
        let misordered = ConversationState.Checkpoint(revision: checkpoint.revision, threadID: checkpoint.threadID,
            order: ["t2", "t3", "t1"], turns: checkpoint.turns, submissions: checkpoint.submissions, historyWindow: nil)

        var restored = ConversationState(conversationID: UUID(), threadID: "thread")
        restored.restore(misordered)

        #expect(restored.order == ["t1", "t2", "t3"])
        #expect(ConversationProjection.project(restored).messages.last?.text == "m29")
    }

    @Test func aQueuedMessageStaysLastWhenAnOlderTurnArrivesLate() throws {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        try replay(&state, 10...19)
        let message = ChatMessage(role: .user, text: "Later")
        state.submitToQueue(message, input: ConversationInput(message.text))
        try replay(&state, 0...9)

        #expect(state.order == ["t1", "t2", ConversationState.localTurnID(message.id)])
    }

    @Test func aMessageThatWasNotSentKeepsItsPlaceWhenHistoryReloadsAroundIt() throws {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        try replay(&state, 0...9)
        let message = ChatMessage(role: .user, text: "Refused", date: Date(timeIntervalSince1970: 10))
        state.submit(message)
        state.submissionFailed(message.id, failure: .rejected("Open in another client"))
        try replay(&state, 10...29)
        let local = ConversationState.localTurnID(message.id)
        #expect(state.order == ["t1", local, "t2", "t3"])

        let saved = try JSONDecoder().decode(ConversationState.Checkpoint.self,
            from: JSONEncoder().encode(state.checkpoint.localRecords))
        var reloaded = ConversationState(conversationID: state.conversationID, threadID: "thread")
        reloaded.restore(saved)
        reloaded.merge(tail(0...29))

        #expect(reloaded.order == ["t1", local, "t2", "t3"])
    }

    @Test func anInterruptedSendKeepsItsPlaceWhenTheConversationContinuesElsewhere() throws {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        try replay(&state, 0...9)
        let message = ChatMessage(role: .user, text: "Interrupted", date: Date(timeIntervalSince1970: 10))
        state.submit(message)

        var reopened = ConversationState(conversationID: state.conversationID, threadID: "thread")
        reopened.restore(state.checkpoint.localRecords)
        reopened.merge(tail(0...29))

        #expect(reopened.order == ["t1", ConversationState.localTurnID(message.id), "t2", "t3"])
        #expect(ConversationProjection.project(reopened).messages.first { $0.id == message.id }?.delivery == .unconfirmed)
    }
}
