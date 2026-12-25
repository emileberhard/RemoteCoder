import Testing
@testable import RemoteCoderCore

struct TranscriptFollowStateTests {
    @Test func trackingAtTheBottomDoesNotEnterHistoryReading() {
        var state = TranscriptFollowState()
        for _ in 0..<3 {
            state.beginUserScroll()
            state.userScrollMoved(atBottom: true)
            #expect(state.isUserScrolling)
            #expect(state.isFollowingLatest)
            let refollowed = state.endUserScroll(at: .latest, endsAtNewerEdge: false)
            #expect(refollowed)
            #expect(state.isFollowingLatest)
        }
    }

    @Test func displacementAwayFromTheBottomEntersHistoryReading() {
        var state = TranscriptFollowState()
        state.beginUserScroll()
        state.userScrollMoved(atBottom: false)
        #expect(!state.isFollowingLatest)
        let refollowed = state.endUserScroll(at: .reading, endsAtNewerEdge: false)
        #expect(!refollowed)
        #expect(!state.isUserScrolling)
        #expect(!state.isFollowingLatest)
        state.followLatest()
        #expect(state.isFollowingLatest)
    }

    @Test func aSmallGapWaitsForGrowthAndYieldsToReading() {
        var state = TranscriptFollowState()
        state.beginUserScroll()
        state.userScrollMoved(atBottom: false)
        let near = state.endUserScroll(at: .nearby, endsAtNewerEdge: false)
        #expect(!near)
        #expect(!state.isFollowingLatest)
        #expect(state.waitsForGrowth)
        state.beginUserScroll()
        #expect(!state.waitsForGrowth)
        let reading = state.endUserScroll(at: .reading, endsAtNewerEdge: false)
        #expect(!reading)
        #expect(!state.waitsForGrowth)
    }

    @Test func passiveGeometryDoesNotChangeFollowing() {
        var state = TranscriptFollowState()
        state.userScrollMoved(atBottom: false)
        #expect(state.isFollowingLatest)
    }

    @Test func returningToTheLoadedNewerEdgeDoesNotFollowLatest() {
        var state = TranscriptFollowState()
        state.beginUserScroll()
        state.userScrollMoved(atBottom: false)
        let refollowed = state.endUserScroll(at: .latest, endsAtNewerEdge: true)
        #expect(!refollowed)
        #expect(!state.isFollowingLatest)
    }

    @Test func completingATopScrollCannotSilentlyReenableFollowing() {
        var state = TranscriptFollowState()
        state.revealRow()
        let followsAfterAnimation = state.endUserScroll(at: .latest, endsAtNewerEdge: false)
        #expect(!followsAfterAnimation)
        #expect(!state.isFollowingLatest)
        state.followLatest()
        #expect(state.isFollowingLatest)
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
