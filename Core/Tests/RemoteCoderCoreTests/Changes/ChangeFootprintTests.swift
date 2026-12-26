import Foundation
import Testing
@testable import RemoteCoderCore

struct ChangeFootprintTests: ConversationHistoryFixtures {
    @Test func aLargeTurnGroupsItsFilesByFolder() throws {
        let footprint = try #require(try footprint("large"))
        #expect(footprint.areas.map(\.name) == ["Core", "RemoteCoder", "web-client", "host-daemon-rs", "docs"])
        #expect(footprint.areas.map(\.files.count).reduce(0, +) == 20)
        #expect(footprint.files == footprint.areas.flatMap(\.files))
        #expect(footprint.lines != nil && footprint.files.contains { $0.lines == nil })
        let file = try #require(footprint.areas.first?.files.first)
        #expect(file.name == "DraftStore.swift")
        #expect(file.directory == "Core/Sources/RemoteCoderCore/Drafts")
        #expect(file.directoryInArea == "Sources/RemoteCoderCore/Drafts")
        let record = try record("large")
        let review = EditsReview(complete: true, checkouts: record.checkouts,
                                 files: record.files.map { EditsReview.File(edit: $0, patch: "") }, capturedAtMs: 0)
        #expect(ChangeFootprint(review, turnID: record.turnId) == footprint)
    }

    @Test func aSmallTurnListsItsFilesAndNamesTheirCheckouts() throws {
        let small = try #require(try footprint("twoFiles"))
        #expect(small.areas.isEmpty && small.files.map(\.name) == ["ComposerView.swift", "change-review.md"])
        #expect(small.lines == ChangeTotals.Lines(additions: 5, deletions: 3))
        let split = try #require(try footprint("twoCheckouts"))
        #expect(split.files.map(\.directory) == ["drafts", "configs"])
        #expect(Set(split.files.map(\.id)).count == 2)
    }

    @Test func onlyACountedTurnHasATotal() throws {
        let partial = try #require(try footprint("incomplete"))
        #expect(partial.fileCount == 341 && !partial.isComplete && partial.lines == nil)
        let huge = try #require(try footprint("huge"))
        #expect(huge.fileCount == 341 && huge.lines == ChangeTotals.Lines(additions: 5102, deletions: 12))
        #expect(try footprint("unknown") == nil)
        #expect(try footprint("undone") == nil)
    }

    @Test func areasStartWhereTheFoldersDiffer() throws {
        let shared = try #require(ChangeFootprint(edits(["src/app/a/1", "src/app/b/1", "src/app/b/2", "src/app/root"])))
        #expect(shared.areas.map(\.name) == ["b", "a", "app"])
        #expect(shared.areas.flatMap(\.files).allSatisfy { $0.directoryInArea.isEmpty })
        let top = try #require(ChangeFootprint(edits(["README.md", "a/1", "a/2", "b/1"])))
        #expect(top.areas.map(\.name) == ["a", "Top level", "b"])
        let single = try #require(ChangeFootprint(edits(["src/app/1", "src/app/2", "src/app/3", "src/app/4"])))
        #expect(single.areas.map(\.name) == ["app"])
    }

    @Test func manyFoldersShareOneLastArea() throws {
        let paths = (0..<9).flatMap { folder in (0..<(folder == 8 ? 2 : 1)).map { "folder\(folder)/\($0)" } }
        let footprint = try #require(ChangeFootprint(edits(paths)))
        #expect(footprint.areas.map(\.name) == ["folder8", "folder0", "folder1", "folder2", "folder3", "Other"])
        #expect(footprint.areas.last?.files.map(\.directoryInArea) == ["folder4", "folder5", "folder6", "folder7"])
    }

    @Test func theCardIsItsOwnRowUntilTheEditsAreUndone() throws {
        let edits = try record("twoFiles")
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        func rows(_ edits: TurnEdits) -> [String] {
            var entries = entries([.agentMessage(id: "reply", text: "Done")], turnID: edits.turnId)
            entries[0].rcTurnEdits = edits
            state.merge(.fixture(wire: entries, turns: [summary(edits.turnId, status: .completed)]))
            return ConversationProjection.project(state).items.map(\.id)
        }
        let shown = rows(edits)
        #expect(shown.count == 2 && shown.last == "footprint-\(edits.turnId)")
        #expect(rows(TurnEdits(turnId: edits.turnId, revision: edits.revision + 1, complete: true, checkouts: [], files: [])) == Array(shown.dropLast()))
    }

    private func edits(_ paths: [String]) -> TurnEdits {
        TurnEdits(turnId: "turn", revision: 1, complete: true, checkouts: ["/repo"], files: paths.map {
            TurnEdits.File(path: $0, checkout: 0, kind: .edited, lines: nil, hasPatch: true)
        })
    }

    private func footprint(_ name: String) throws -> ChangeFootprint? { ChangeFootprint(try record(name)) }

    private func record(_ name: String) throws -> TurnEdits {
        let records = try JSONDecoder().decode([String: TurnEdits].self, from: ProtocolFixtures.data(at: "changes/turn-edits.json"))
        return try #require(records[name])
    }
}
