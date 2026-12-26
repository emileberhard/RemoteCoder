import Foundation
import Testing
@testable import RemoteCoderCore

struct TurnEditsTests: ConversationHistoryFixtures {
    @Test func sharedRecordsKeepUnknownApartFromZero() throws {
        let records = try fixture()
        let large = try #require(records["large"])
        #expect(large.totals == ChangeTotals(files: 20, lines: .init(additions: 554, deletions: 81)))
        #expect(large.files.filter { $0.kind == .deleted }.map(\.path) == ["Core/Sources/RemoteCoderCore/Drafts/LegacyDraftCache.swift"])
        #expect(records["twoFiles"]?.totals.lines == ChangeTotals.Lines(additions: 5, deletions: 3))
        let split = try #require(records["twoCheckouts"])
        #expect(Set(split.files.map(split.id)).count == 2)
        #expect(records["incomplete"]?.totals == ChangeTotals(files: 341, lines: nil, isComplete: false))
        #expect(records["huge"]?.totals == ChangeTotals(files: 341, lines: .init(additions: 5102, deletions: 12)))
        #expect(records["unknown"].map { !$0.complete && $0.files.isEmpty } == true)
        #expect(records["undone"].map { $0.complete && $0.files.isEmpty } == true)
    }

    @Test func aFileOutsideTheListedCheckoutsIsRejected() {
        let wire = #"{"turnId":"t","revision":1,"complete":true,"checkouts":[],"files":[{"path":"a","checkout":0,"kind":"added","hasPatch":true}],"unlistedFiles":0}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(TurnEdits.self, from: Data(wire.utf8)) }
    }

    @Test func historyAndUpdatesKeepTheNewestRecordOfATurn() throws {
        let live = try #require(try fixture()["twoFiles"])
        let settled = TurnEdits(turnId: live.turnId, revision: live.revision + 1, complete: true, checkouts: [], files: [])
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        func read(_ edits: TurnEdits) {
            var rows = entries([.agentMessage(id: "reply", text: "Done")], turnID: live.turnId)
            rows[0].rcTurnEdits = edits
            state.merge(.fixture(wire: rows, turns: [summary(live.turnId, status: .completed)]))
        }
        read(live)
        #expect(state.turns[live.turnId]?.edits == live)
        let frame = try JSONEncoder().encode(Update(params: .init(threadId: "thread", edits: settled)))
        guard case .turnEdits(_, let decoded) = ServerNotification.decode(method: "edits/updated", frame: frame) else {
            Issue.record("Expected turn edits")
            return
        }
        #expect(decoded == settled)
        read(decoded)
        read(live)
        #expect(state.turns[live.turnId]?.edits == settled)

        let resumed = TurnEdits(turnId: live.turnId, revision: settled.revision + 1, complete: false, checkouts: [], files: [])
        state.mergeObservation(header: .historyFixture(), checkpoint: .init(turnsBackwardsCursor: nil,
            itemsBackwardsCursor: nil, activeTurn: nil, historyUnavailable: false, liveItems: [
                .init(turnId: live.turnId, item: .agentMessage(id: "reply", text: "Do"), isComplete: false, rcTurnEdits: resumed)
            ]), history: .init(turns: [], entries: [], update: nil))
        #expect(state.turns[live.turnId]?.edits == resumed)
    }

    private struct Update: Encodable {
        struct Params: Encodable {
            let threadId: String
            let edits: TurnEdits
        }

        let params: Params
    }

    private func fixture() throws -> [String: TurnEdits] {
        try JSONDecoder().decode([String: TurnEdits].self, from: ProtocolFixtures.data(at: "changes/turn-edits.json"))
    }
}
