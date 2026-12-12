struct TranscriptFollowState {
    enum Rest { case latest, nearby, reading }

    private var rest = Rest.latest
    var isFollowingLatest: Bool { rest == .latest }
    var waitsForGrowth: Bool { rest == .nearby && !isUserScrolling }
    private(set) var isUserScrolling = false

    mutating func beginUserScroll() {
        isUserScrolling = true
    }

    mutating func userScrollMoved(atBottom: Bool) {
        guard isUserScrolling, !atBottom else { return }
        rest = .reading
    }

    mutating func endUserScroll(at destination: Rest, of items: [ChatStreamItem]) -> Bool {
        guard isUserScrolling else { return false }
        isUserScrolling = false
        rest = items.endsAtNewerHistoryEdge ? .reading : destination
        return isFollowingLatest
    }

    mutating func readHistory() {
        rest = .reading
    }

    mutating func revealRow() {
        isUserScrolling = false
        rest = .reading
    }

    mutating func followLatest() {
        isUserScrolling = false
        rest = .latest
    }
}
