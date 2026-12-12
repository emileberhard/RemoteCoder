import Foundation

enum ConversationHeaderRetention {
    static let countLimit = 1_024

    struct Result: Sendable {
        let threads: [ConversationHeader]
        let discarded: Bool
    }

    static func retain(_ threads: [ConversationHeader], prioritizing protectedIDs: Set<String>, pinned pinIDs: Set<String>, promoting promotedIDs: Set<String>) -> Result {
        let ordered = ConversationHeaderStore.merging(current: threads, fetched: [])
        guard ordered.count > countLimit else { return Result(threads: ordered, discarded: false) }
        func tier(_ header: ConversationHeader) -> Int {
            if protectedIDs.contains(header.id) { return 0 }
            if pinIDs.contains(header.id) { return 1 }
            if promotedIDs.contains(header.id) { return 2 }
            return 3
        }
        let kept = Set(ordered.sorted { tier($0) < tier($1) }.prefix(countLimit).map(\.id))
        return Result(threads: ordered.filter { kept.contains($0.id) }, discarded: true)
    }
}
