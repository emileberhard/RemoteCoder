import Foundation

/// Which agent backend runs a conversation.
///
/// The gateway routes by thread id once a thread exists; the provider is only
/// sent explicitly when starting a new one.
enum AgentProvider: String, Codable, Sendable, CaseIterable {
    case codex
    case claude
    case antigravity

    /// Thread ids the gateway assigns to this provider.
    static let claudeThreadPrefix = "claude_"
    static let antigravityThreadPrefix = "antigravity_"
    static let antigravityModelPrefix = "antigravity/"

    static func provider(forThreadID threadID: String) -> AgentProvider {
        if threadID.hasPrefix(claudeThreadPrefix) { return .claude }
        if threadID.hasPrefix(antigravityThreadPrefix) { return .antigravity }
        return .codex
    }

    var displayName: String {
        switch self {
        case .codex:
            return "Codex"
        case .claude:
            return "Claude"
        case .antigravity:
            return "Antigravity"
        }
    }

    var acceptsAttachments: Bool {
        switch self {
        case .codex, .claude: true
        case .antigravity: false
        }
    }

    var replaysFromGatewayHistory: Bool {
        switch self {
        case .codex: false
        case .claude, .antigravity: true
        }
    }

    var steersRunningTurns: Bool {
        switch self {
        case .codex, .claude: true
        case .antigravity: false
        }
    }

    var forksConversations: Bool {
        switch self {
        case .codex, .claude: true
        case .antigravity: false
        }
    }

    var compactsOnRequest: Bool {
        switch self {
        case .codex, .claude: true
        case .antigravity: false
        }
    }

    var tracksChanges: Bool {
        switch self {
        case .codex, .claude: true
        case .antigravity: false
        }
    }

    var regeneratesTitles: Bool {
        switch self {
        case .codex, .claude: true
        case .antigravity: false
        }
    }

    var asksAsyncQuestions: Bool {
        switch self {
        case .codex: true
        case .claude, .antigravity: false
        }
    }
}

enum AgentProviderError: LocalizedError {
    case workingDirectoryRequired(AgentProvider)
    case forkRequiresProvider(AgentProvider)

    var errorDescription: String? {
        switch self {
        case .workingDirectoryRequired(let provider):
            return "\(provider.displayName) needs a working directory. Pick one from the folder button before sending."
        case .forkRequiresProvider(let provider):
            return "This edit forks a \(provider.displayName) conversation. Choose a \(provider.displayName) model before sending."
        }
    }
}
