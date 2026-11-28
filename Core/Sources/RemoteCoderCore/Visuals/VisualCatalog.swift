import Foundation

struct VisualID: Hashable, Sendable, Codable {
    let conversation: ConversationAddress
    let title: String
}

struct VisualVersion: Hashable, Sendable {
    let reference: HTMLVisualReference
    let itemID: String
    let turnID: String
}

struct Visual: Hashable, Sendable, Identifiable {
    let id: VisualID
    let earlier: [VisualVersion]
    let latest: VisualVersion
    var versions: [VisualVersion] { earlier + [latest] }
}

struct VisualCatalog: Sendable, Equatable {
    static let empty = VisualCatalog(visuals: [], coversNewestHistory: false)
    let visuals: [Visual]
    let coversNewestHistory: Bool
    private let byTitle: [Data: Int]

    init(visuals: [Visual], coversNewestHistory: Bool) {
        self.visuals = visuals
        self.coversNewestHistory = coversNewestHistory
        byTitle = Dictionary(uniqueKeysWithValues: visuals.enumerated().map { (Data($0.element.id.title.utf8), $0.offset) })
    }

    func visual(titled title: String) -> Visual? {
        byTitle[Data(title.utf8)].map { visuals[$0] }
    }

    func visual(containing digest: String) -> Visual? {
        visuals.first { $0.versions.contains { $0.reference.digest == digest } }
    }

    static func assemble(conversation: ConversationAddress, publications: [PublishedVisual],
                         coversNewestHistory: Bool) -> VisualCatalog {
        let byTitle = Dictionary(grouping: publications, by: { Data($0.title.utf8) })
        let visuals = publications.compactMap { publication -> Visual? in
            guard let versions = byTitle[Data(publication.title.utf8)],
                  versions.last == publication else { return nil }
            return Visual(id: VisualID(conversation: conversation, title: publication.title),
                          earlier: versions.dropLast().map(\.version), latest: publication.version)
        }
        return VisualCatalog(visuals: visuals, coversNewestHistory: coversNewestHistory)
    }
}

struct PublishedVisual: Sendable, Equatable {
    let title: String
    let version: VisualVersion
}

struct VisualRow: Sendable, Equatable {
    enum Placement: Sendable { case latest, earlier }
    let visual: VisualID
    let version: VisualVersion
    var placement: Placement
    var itemID: String { version.itemID }
    var turnID: String { version.turnID }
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
