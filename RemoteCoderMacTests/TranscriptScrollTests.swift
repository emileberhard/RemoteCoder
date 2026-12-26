import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import RemoteCoder

struct TranscriptScrollTests {
    @MainActor @Test func rowsRebuiltFromTheFirstChangeMatchRowsBuiltAfresh() {
        let projection = TranscriptRowProjection()
        var reply = ChatMessage(role: .codex, text: "Reply", isStreaming: true)
        let question = ChatStreamItem.message(ChatMessage(role: .user, text: "Question"))
        let queued = ChatStreamItem.message(ChatMessage(role: .user, text: "Queued"))
        let older = ChatStreamItem.message(ChatMessage(role: .codex, text: "Older"))
        var stream = TranscriptStream([question, .message(reply), queued])
        var seen: Set<String> = []

        func expectFreshRows(_ items: [ChatStreamItem]) {
            stream = TranscriptStream(items, following: stream)
            let rows = projection.rows(for: stream)
            #expect(rows == TranscriptRowProjection().rows(for: stream))
            #expect(rows.allSatisfy { projection.row(for: $0.id) == $0 })
            seen.formUnion(rows.map(\.id))
            #expect(seen.subtracting(rows.map(\.id)).allSatisfy { projection.row(for: $0) == nil })
        }

        expectFreshRows([question, .message(reply), queued])
        reply.text = "Reply that ended"
        reply.isStreaming = false
        expectFreshRows([question, .message(reply), queued])
        expectFreshRows([older, question, .message(reply), queued])
        expectFreshRows([older, .message(reply)])
        let shown = projection.currentRows
        #expect(projection.rows(for: TranscriptStream([older, older], following: stream)) == shown)
        expectFreshRows([older, .message(reply), queued])
        expectFreshRows([])
    }

    @MainActor @Test func returningToAnOpenHostKeepsTheBookmarkAndDoesNotReplayAcceptedCommands() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let workspace = fixture.workspace
        let screen = try #require(workspace.screen(for: fixture.mini.id))
        screen.activeConversation = try fixture.thread("reading", updatedAt: 1)
        let address = try #require(screen.openAddress)
        screen.requestTranscriptRow("send", anchor: .top, motion: .animated)
        let send = try #require(screen.pendingTranscriptRequest)
        screen.revealTranscriptRow("match", highlighted: true)
        let find = try #require(screen.pendingTranscriptRequest)
        #expect(!screen.consumeTranscriptRequest(send.token))
        #expect(screen.consumeTranscriptRequest(find.token))
        #expect(!screen.consumeTranscriptRequest(find.token))
        #expect(screen.highlightedTranscriptRowID == "match")
        let position = screen.transcriptReadingPosition
        let anchor = try #require(TranscriptReadingAnchor(rowID: "older",
            frame: CGRect(x: 0, y: -70, width: 400, height: 600),
            viewport: CGRect(x: 0, y: 0, width: 400, height: 300)))
        position.record(isFollowingLatest: false, anchor: anchor)
        workspace.select(hostID: fixture.book.id)
        workspace.selectConversation(at: address)
        #expect(workspace.selectedScreen === screen)
        #expect(screen.pendingTranscriptRequest == nil)
        #expect(screen.transcriptReadingPosition === position)
        #expect(position.anchor == anchor)
        screen.requestTranscriptRow("send", anchor: .top, motion: .animated)
        #expect(screen.highlightedTranscriptRowID == nil)
        let repeated = try #require(screen.pendingTranscriptRequest)
        #expect(screen.consumeTranscriptRequest(repeated.token))
    }

    @MainActor @Test func aLateBookmarkBindsToTheSameViewportUntilAnExplicitSwitch() throws {
        let viewport = AppKitTranscriptViewport(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
        defer { viewport.tearDown() }
        let initial = TranscriptReadingPosition()
        let presentation = TranscriptNativePresentation(readingPosition: initial)
        let id = MacTranscriptIdentity(scope: UUID(), transcript: "first")
        let first = try #require(viewport.select(id, presentation: presentation, position: initial,
            retention: nil, destination: .rows, background: CGColor.white))
        let position = TranscriptReadingPosition()
        position.record(isFollowingLatest: false, anchor: TranscriptReadingAnchor(rowID: "older",
            frame: CGRect(x: 0, y: -30, width: 640, height: 600), viewport: viewport.bounds))
        let rebound = try #require(viewport.select(id, presentation: presentation, position: position,
            retention: nil, destination: .rows, background: CGColor.white))
        rebound.bindReadingPosition(position)
        #expect(rebound === first)
        #expect(!presentation.follow.isFollowingLatest)
        rebound.alignRow("prompt", anchor: .top, animated: false, completion: {})
        #expect(position.topAlignedTurn == "prompt")
        #expect(initial.topAlignedTurn == nil)
        let draft = MacTranscriptIdentity(scope: id.scope, transcript: "draft")
        _ = viewport.select(draft, presentation: TranscriptNativePresentation(readingPosition: initial),
            position: initial, retention: nil, destination: .empty, background: CGColor.white)
        #expect(viewport.active == nil)
        #expect(first.superview == nil)
        #expect(position.anchor?.rowOffset == 30)
    }

    @MainActor @Test func findOnlyNavigatesCompletedResultsAndClearsTheHighlightOnDismissal() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.selectedScreen)
        let find = TranscriptFind()
        find.present()
        find.query = "one"
        find.show(["first", "last"], in: screen)
        #expect(screen.highlightedTranscriptRowID == "last")
        find.move(.next, in: screen)
        #expect(screen.highlightedTranscriptRowID == "first")
        find.query = "two"
        #expect(!find.hasMatches)
        #expect(find.matches == nil)
        find.show([], in: screen)
        #expect(screen.highlightedTranscriptRowID == nil)
        find.query = "one"
        find.show(["last"], in: screen)
        find.dismiss(in: screen)
        #expect(screen.highlightedTranscriptRowID == nil)
    }

    @Test func onlyAShortTopAlignedTurnGetsTheMissingViewportHeight() {
        #expect(TranscriptLayout.tailPadding(heights: [100, 500, 60, 40, 20],
            latestTurnIndex: 2, viewportHeight: 700) == 556)
        #expect(TranscriptLayout.tailPadding(heights: [60, 900, 20],
            latestTurnIndex: 0, viewportHeight: 700) == 0)
        #expect(TranscriptLayout.tailPadding(heights: [100, 20],
            latestTurnIndex: nil, viewportHeight: 700) == 0)
        #expect(TranscriptLayout.tailPadding(heights: [],
            latestTurnIndex: nil, viewportHeight: 700) == 0)
    }
}
