import Synchronization

struct TranscriptStream: Equatable, Sendable {
    private static let latestRevision = Atomic<UInt64>(0)
    static let empty = TranscriptStream([])

    let items: [ChatStreamItem]
    let revisions: [UInt64]

    init(_ items: [ChatStreamItem], following previous: TranscriptStream? = nil) {
        self.items = items
        guard let previous else {
            revisions = items.map { _ in Self.nextRevision() }
            return
        }
        var positions: [String: Int]?
        revisions = items.indices.map { index in
            let item = items[index]
            if previous.items.indices.contains(index), previous.items[index].id == item.id {
                return previous.items[index].showsSameRow(as: item) ? previous.revisions[index] : Self.nextRevision()
            }
            let known = positions ?? Dictionary(previous.items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            positions = known
            guard let position = known[item.id], previous.items[position].showsSameRow(as: item) else { return Self.nextRevision() }
            return previous.revisions[position]
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.revisions == rhs.revisions }

    func continues(_ previous: TranscriptStream) -> Bool {
        let shared = max(1, max(previous.items.count, items.count) - Self.liveStep)
        guard previous.items.count >= shared, items.count >= shared else { return false }
        return (0..<shared).allSatisfy { revisions[$0] == previous.revisions[$0] || items[$0].id == previous.items[$0].id }
    }

    private static var liveStep: Int { 3 }

    private static func nextRevision() -> UInt64 { latestRevision.wrappingAdd(1, ordering: .relaxed).newValue }
}

private extension ChatStreamItem {
    func showsSameRow(as next: ChatStreamItem) -> Bool {
        guard case .message(var shown) = self, case .message(let message) = next, shown.isStreaming, message.isStreaming else {
            return self == next
        }
        shown.text = message.text
        return shown == message
    }
}
