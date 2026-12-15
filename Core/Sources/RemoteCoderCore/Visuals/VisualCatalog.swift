import Foundation

struct VisualID: Hashable, Sendable, Codable {
    let conversation: ConversationAddress
    let title: String
}

struct VisualVersion: Hashable, Sendable {
    let reference: HTMLVisualReference
    let itemID: String
}

struct Visual: Hashable, Sendable, Identifiable {
    let title: String
    var id: Data { Data(title.utf8) }
    let earlier: [VisualVersion]
    let latest: VisualVersion
    var versions: [VisualVersion] { earlier + [latest] }
}

struct VisualCatalog: Sendable, Equatable {
    static let empty = VisualCatalog(visuals: [], coversNewestHistory: false, coversOldestHistory: false)
    let visuals: [Visual]
    let coversNewestHistory: Bool
    let coversOldestHistory: Bool
    var isComplete: Bool { coversNewestHistory && coversOldestHistory }
    private let byTitle: [Data: Int]

    init(visuals: [Visual], coversNewestHistory: Bool, coversOldestHistory: Bool) {
        self.visuals = visuals
        self.coversNewestHistory = coversNewestHistory
        self.coversOldestHistory = coversOldestHistory
        byTitle = Dictionary(visuals.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { _, latest in latest })
    }

    func visual(titled title: String) -> Visual? {
        byTitle[Data(title.utf8)].map { visuals[$0] }
    }

    static func assemble(publications: [PublishedVisual],
                         coversNewestHistory: Bool, coversOldestHistory: Bool) -> VisualCatalog {
        let byTitle = Dictionary(grouping: publications, by: { Data($0.title.utf8) })
        var seen: Set<Data> = []
        let newestFirst = publications.reversed().compactMap { publication -> Visual? in
            let title = Data(publication.title.utf8)
            guard seen.insert(title).inserted, let versions = byTitle[title] else { return nil }
            return Visual(title: publication.title,
                          earlier: versions.dropLast().map(\.version), latest: publication.version)
        }
        return VisualCatalog(visuals: Array(newestFirst.reversed()), coversNewestHistory: coversNewestHistory,
                             coversOldestHistory: coversOldestHistory)
    }
}

struct PublishedVisual: Sendable, Equatable {
    let title: String
    let version: VisualVersion
}

struct VisualRow: Sendable, Equatable {
    enum Placement: Sendable { case latest, earlier }
    let title: String
    let turnID: String?
    let version: VisualVersion
    var placement: Placement
    var reply: MessageActionTarget?
    var replyEdits: ReplyEdits?
    var itemID: String { version.itemID }
    var rowID: String { "published-visual-\(itemID)" }
}

extension VisualID {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.conversation == rhs.conversation && lhs.title.utf8.elementsEqual(rhs.title.utf8)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(conversation)
        for byte in title.utf8 { hasher.combine(byte) }
    }
}
