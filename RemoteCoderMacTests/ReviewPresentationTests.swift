import Testing
@testable import RemoteCoder

@MainActor
struct ReviewPresentationTests {
    @Test func navigationKeepsDraftsWithTheirConversationAndClient() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let source = try #require(fixture.workspace.screen(for: fixture.mini.id))
        let other = try #require(fixture.workspace.screen(for: fixture.book.id))
        source.setActiveSessionID("shared")
        other.setActiveSessionID("shared")
        let reviews = ReviewPresentation()
        try #require(reviews.open(on: source, turnID: "turn", file: nil))
        let original = try #require(reviews.visibleReview(for: source))
        let anchor = ReviewNote.Anchor(file: .init(checkout: "/repo", path: "File.swift"), line: 4, side: .addition, excerpt: "value")
        original.comment(on: anchor)
        original.notes[anchor]?.text = "Keep this"

        #expect(reviews.visibleReview(for: other) == nil)
        reviews.follow(other)
        #expect(reviews.model == nil)
        #expect(!original.isRefreshing)
        source.setActiveSessionID("second")
        reviews.follow(source)
        #expect(reviews.model == nil)
        try #require(reviews.open(on: source, turnID: nil, file: nil))
        let second = try #require(reviews.visibleReview(for: source))
        #expect(second.notes.isEmpty)

        source.setActiveSessionID("shared")
        reviews.follow(source)
        #expect(!second.isRefreshing)
        #expect(reviews.visibleReview(for: source) == nil)
        try #require(reviews.open(on: source, turnID: "turn", file: nil))
        let restored = try #require(reviews.visibleReview(for: source))
        #expect(restored.notes[anchor]?.text == "Keep this")
        #expect(restored.isRefreshing)
        restored.stop()
    }

    @Test func reviewAllKeepsTheLastFileVisitedAndItsComments() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.selectedScreen)
        screen.setActiveSessionID("files")
        let edits = TurnEdits(turnId: "turn", revision: 1, complete: true, checkouts: ["/repo"], files: [
            .init(path: "First.swift", checkout: 0, kind: .added, lines: .init(additions: 1, deletions: 0), hasPatch: true),
            .init(path: "Second.swift", checkout: 0, kind: .added, lines: .init(additions: 1, deletions: 0), hasPatch: true)
        ])
        let footprint = try #require(ChangeFootprint(edits))
        let first = try #require(footprint.files.first?.id)
        let second = try #require(footprint.files.last?.id)
        let reviews = ReviewPresentation()
        let open = ReviewPresentation.OpenFile(footprint: footprint, file: first)
        try #require(reviews.open(on: screen, turnID: edits.turnId, file: open))
        let model = try #require(reviews.visibleReview(for: screen))
        defer { model.stop() }
        reviews.show(second)
        let anchor = ReviewNote.Anchor(file: second, line: 1, side: .addition, excerpt: "second")
        model.comment(on: anchor)
        model.notes[anchor]?.text = "Check here"
        reviews.show(nil)
        #expect(reviews.file == nil)
        #expect(model.openedFile == second)
        #expect(model.commentsPrompt()?.contains("Second.swift:1") == true)
    }
}
