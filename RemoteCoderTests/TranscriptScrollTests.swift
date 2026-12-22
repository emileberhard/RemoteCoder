import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import RemoteCoder

struct TranscriptScrollTests {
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
        let followsAfterAnimation = state.endUserScroll(at: .latest, of: [])
        #expect(!followsAfterAnimation)
        #expect(!state.isFollowingLatest)
    }

    @Test func onlyAnExplicitJumpOrUserScrollToTheEndFollows() {
        var state = TranscriptFollowState()
        state.beginUserScroll()
        let followsAwayFromBottom = state.endUserScroll(at: .reading, of: [])
        #expect(!followsAwayFromBottom)
        #expect(!state.isFollowingLatest)
        state.beginUserScroll()
        let followsAtBottom = state.endUserScroll(at: .latest, of: [])
        #expect(followsAtBottom)
        #expect(state.isFollowingLatest)
        state.revealRow()
        state.followLatest()
        #expect(state.isFollowingLatest)
    }

    @Test func restingOnANewerHistoryEdgeKeepsReadingInsteadOfFollowing() {
        let latest = ChatStreamItem.message(ChatMessage(role: .codex, text: "Loaded page"))
        var state = TranscriptFollowState()
        state.beginUserScroll()
        let followsAtNewerEdge = state.endUserScroll(at: .latest, of: [latest, .historyEdge(HistoryEdge(kind: .newer, cursor: "later"))])
        #expect(!followsAtNewerEdge)
        #expect(!state.isFollowingLatest)
        state.beginUserScroll()
        let followsAtLatest = state.endUserScroll(at: .latest, of: [latest])
        #expect(followsAtLatest)
    }

    @Test func anAutomaticHistoryReadDoesNotEndTheUsersDrag() {
        var state = TranscriptFollowState()
        state.beginUserScroll()
        state.readHistory()
        #expect(state.isUserScrolling)
        #expect(!state.isFollowingLatest)
        let follows = state.endUserScroll(at: .latest, of: [])
        #expect(follows)
        #expect(!state.isUserScrolling)
    }
}
