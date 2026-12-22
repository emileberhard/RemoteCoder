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

    @Test func aShortLatestTurnGetsOnlyTheMissingViewportHeight() {
        #expect(TranscriptLayout.tailPadding(heights: [100, 500, 60, 40, 20],
            latestTurnIndex: 2, minimumTurnHeight: 700) == 588)
    }

    @Test func aLongTurnAndHistoryWithoutAUserNeedNoExtraSpace() {
        #expect(TranscriptLayout.tailPadding(heights: [60, 900, 20],
            latestTurnIndex: 0, minimumTurnHeight: 700) == 0)
        #expect(TranscriptLayout.tailPadding(heights: [100, 20],
            latestTurnIndex: nil, minimumTurnHeight: 700) == 0)
        #expect(TranscriptLayout.tailPadding(heights: [],
            latestTurnIndex: nil, minimumTurnHeight: 700) == 0)
    }

    @Test func completingATopScrollCannotSilentlyReenableFollowing() {
        var state = TranscriptFollowState()
        state.revealRow()
        let followsAfterAnimation = state.endUserScroll(at: .latest, endsAtNewerEdge: false)
        #expect(!followsAfterAnimation)
        #expect(!state.isFollowingLatest)
    }

    @Test func onlyAnExplicitJumpOrUserScrollToTheEndFollows() {
        var state = TranscriptFollowState()
        state.beginUserScroll()
        let followsAwayFromBottom = state.endUserScroll(at: .reading, endsAtNewerEdge: false)
        #expect(!followsAwayFromBottom)
        #expect(!state.isFollowingLatest)
        state.beginUserScroll()
        let followsAtBottom = state.endUserScroll(at: .latest, endsAtNewerEdge: false)
        #expect(followsAtBottom)
        #expect(state.isFollowingLatest)
        state.revealRow()
        state.followLatest()
        #expect(state.isFollowingLatest)
    }

    @Test func restingOnANewerHistoryEdgeKeepsReadingInsteadOfFollowing() {
        var state = TranscriptFollowState()
        state.beginUserScroll()
        let followsAtNewerEdge = state.endUserScroll(at: .latest, endsAtNewerEdge: true)
        #expect(!followsAtNewerEdge)
        #expect(!state.isFollowingLatest)
        state.beginUserScroll()
        let followsAtLatest = state.endUserScroll(at: .latest, endsAtNewerEdge: false)
        #expect(followsAtLatest)
    }

    @Test func anAutomaticHistoryReadDoesNotEndTheUsersDrag() {
        var state = TranscriptFollowState()
        state.beginUserScroll()
        state.readHistory()
        #expect(state.isUserScrolling)
        #expect(!state.isFollowingLatest)
        let follows = state.endUserScroll(at: .latest, endsAtNewerEdge: false)
        #expect(follows)
        #expect(!state.isUserScrolling)
    }
}
