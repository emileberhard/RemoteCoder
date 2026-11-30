import Foundation

enum ConversationListPosition: Equatable, Sendable {
    case notLoaded
    case next(String)
    case end

    var canLoad: Bool { self != .end }
    var cursor: String? {
        if case let .next(cursor) = self { return cursor }
        return nil
    }
}

struct ConversationListContinuation: Equatable, Sendable {
    var codex: ConversationListPosition = .notLoaded
    var claude: ConversationListPosition = .notLoaded
    var antigravity: ConversationListPosition = .notLoaded
    var canLoad: Bool { AgentProvider.allCases.contains { self[$0].canLoad } }

    subscript(provider: AgentProvider) -> ConversationListPosition {
        get {
            switch provider {
            case .codex: codex
            case .claude: claude
            case .antigravity: antigravity
            }
        }
        set {
            switch provider {
            case .codex: codex = newValue
            case .claude: claude = newValue
            case .antigravity: antigravity = newValue
            }
        }
    }
}
