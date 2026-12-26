import Foundation

struct ReviewNote: Equatable, Sendable {
    struct Anchor: Hashable, Sendable {
        let file: TurnEdits.File.ID
        let line: Int
        let side: DiffLine.Kind
        let excerpt: String
    }

    let anchor: Anchor
    let text: String

    static let quotedCharacters = 200

    static func prompt(_ notes: [ReviewNote]) -> String? {
        var sections: [String] = []
        var checkout: String?
        for note in notes {
            let text = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if note.anchor.file.checkout != checkout {
                checkout = note.anchor.file.checkout
                sections.append("Review comments on your changes in \(note.anchor.file.checkout):")
            }
            sections.append("\(location(of: note.anchor))\n> \(marker(of: note.anchor)) \(quote(note.anchor.excerpt))\n\(text)")
        }
        return sections.isEmpty ? nil : sections.joined(separator: "\n\n")
    }

    private static func location(of anchor: Anchor) -> String {
        let location = "\(anchor.file.path):\(anchor.line)"
        return anchor.side == .deletion ? "\(location) (removed line)" : location
    }

    private static func marker(of anchor: Anchor) -> String {
        switch anchor.side {
        case .addition: "+"
        case .deletion: "-"
        case .context: " "
        }
    }

    private static func quote(_ excerpt: String) -> String {
        excerpt.count > quotedCharacters ? excerpt.prefix(quotedCharacters) + "…" : excerpt
    }
}
