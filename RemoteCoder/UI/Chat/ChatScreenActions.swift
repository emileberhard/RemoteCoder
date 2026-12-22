import Foundation

@MainActor
final class ChatScreenActions {
    struct Handlers {
        let dismissComposerFocus: () -> Void
        let focusComposer: () -> Void
        let selectConversation: (ConversationAddress, HapticEvent?) -> ChatWorkspaceModel.ConversationSwitchOutcome
        let selectSearchResult: (ConversationSearchRow) -> ChatWorkspaceModel.ConversationSwitchOutcome
        let askSearch: () -> Void
        let openDraft: (UnsentDraftAddress) -> Void
        let startNewChat: (UUID) -> Void
        let showSettings: () -> Void
        let forkConversation: (ConversationAddress) -> Void
        let editAsFork: (ChatMessage) -> Void
        let reviewChanges: () -> Void
        let openVoiceMode: () -> Void
        let revealQuestion: (QuestionPrompt) -> Void
        let askAgentParent: (ConversationAddress) -> Void
    }

    private var handlers: Handlers?

    func bind(_ handlers: Handlers) { self.handlers = handlers }

    func dismissComposerFocus() { handlers?.dismissComposerFocus() }
    func focusComposer() { handlers?.focusComposer() }

    @discardableResult
    func selectConversation(_ address: ConversationAddress, feedback: HapticEvent? = .selection) -> ChatWorkspaceModel.ConversationSwitchOutcome {
        handlers?.selectConversation(address, feedback) ?? .unchanged
    }

    func selectSearchResult(_ row: ConversationSearchRow) -> ChatWorkspaceModel.ConversationSwitchOutcome {
        handlers?.selectSearchResult(row) ?? .unchanged
    }

    func askSearch() { handlers?.askSearch() }
    func openDraft(_ address: UnsentDraftAddress) { handlers?.openDraft(address) }
    func startNewChat(onHostID hostID: UUID) { handlers?.startNewChat(hostID) }
    func showSettings() { handlers?.showSettings() }
    func forkConversation(_ address: ConversationAddress) { handlers?.forkConversation(address) }
    func editAsFork(_ message: ChatMessage) { handlers?.editAsFork(message) }
    func reviewChanges() { handlers?.reviewChanges() }
    func openVoiceMode() { handlers?.openVoiceMode() }
    func reveal(question: QuestionPrompt) { handlers?.revealQuestion(question) }
    func askAgentParent(at address: ConversationAddress) { handlers?.askAgentParent(address) }
}
