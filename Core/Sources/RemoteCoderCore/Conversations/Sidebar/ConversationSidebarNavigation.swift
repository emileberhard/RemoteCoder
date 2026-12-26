import Foundation

enum ConversationSidebarNavigation {
    enum Direction: Sendable {
        case previous, next
    }

    enum Key {
        case move(Direction), digit(Int)

        init?(input: String, up: String, down: String) {
            switch input {
            case up: self = .move(.previous)
            case down: self = .move(.next)
            default:
                guard input.utf8.count == 1, let position = Int(input), (1...9).contains(position) else { return nil }
                self = .digit(position)
            }
        }

        func destination(from current: ConversationAddress?, in items: [ConversationSidebarItem]) -> ConversationAddress? {
            switch self {
            case .move(let direction):
                return neighbor(direction, of: current, in: rows(of: items))
            case .digit(let position):
                let chats = ConversationSidebarSections.sections(of: items).flatMap { section -> [ConversationSidebarRow] in
                    switch section.kind {
                    case .chats, .unsectioned, .project: section.rows
                    case .pinned, .automations, .settled: []
                    }
                }
                return address(atPosition: position, in: chats)
            }
        }
    }

    static func rows(of items: [ConversationSidebarItem]) -> [ConversationSidebarRow] {
        items.compactMap { item in
            if case .row(let row) = item { row } else { nil }
        }
    }

    static func neighbor(
        _ direction: Direction, of current: ConversationAddress?, in rows: [ConversationSidebarRow]
    ) -> ConversationAddress? {
        guard let index = current.flatMap({ current in rows.firstIndex { $0.address == current } }) else {
            return direction == .next ? rows.first?.address : rows.last?.address
        }
        let neighbor = direction == .next ? index + 1 : index - 1
        return rows.indices.contains(neighbor) ? rows[neighbor].address : nil
    }

    static func address(atPosition position: Int, in rows: [ConversationSidebarRow]) -> ConversationAddress? {
        rows.indices.contains(position - 1) ? rows[position - 1].address : nil
    }

    static func nextNeedingAttention(
        after current: ConversationAddress?, in rows: [ConversationSidebarRow]
    ) -> ConversationAddress? {
        let start = current.flatMap { current in rows.firstIndex { $0.address == current } }
        let candidates = start.map { Array(rows[($0 + 1)...] + rows[..<$0]) } ?? rows
        return candidates.first { $0.needsInput && ($0.questionCount ?? 0) > 0 }?.address
            ?? candidates.first(where: \.needsInput)?.address
            ?? candidates.first(where: \.isUnread)?.address
    }
}
