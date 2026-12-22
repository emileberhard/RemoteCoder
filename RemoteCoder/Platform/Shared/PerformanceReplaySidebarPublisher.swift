#if RC_PERF_HARNESS
import SwiftUI

@MainActor
struct PerformanceReplaySidebarControl {
    let owner: UUID
    let isPersistent: Bool
    let isOpen: () -> Bool
    let toggle: () -> Void
    let select: (ConversationAddress) -> ChatWorkspaceModel.ConversationSwitchOutcome
    let startNewChat: (UUID) -> Void
    let outdateList: () -> Void
}

struct PerformanceReplaySidebarPublisher: View {
    let window: ChatWindowModel
    let history: DrawerHistory
    let isPersistent: Bool
    let isOpen: () -> Bool
    let toggle: () -> Void
    let select: (ConversationAddress) -> ChatWorkspaceModel.ConversationSwitchOutcome
    let startNewChat: (UUID) -> Void
    @State private var owner = UUID()

    var body: some View {
        window.performanceSidebar = PerformanceReplaySidebarControl(owner: owner, isPersistent: isPersistent, isOpen: isOpen, toggle: toggle,
                                                                   select: select, startNewChat: startNewChat, outdateList: history.swapTwoChats)
        return Color.clear.frame(width: 0, height: 0).onDisappear {
            if window.performanceSidebar?.owner == owner { window.performanceSidebar = nil }
        }
    }
}

private extension DrawerHistory {
    func swapTwoChats() {
        guard let shown = snapshot else { return }
        var items = shown.items
        let chats = items.indices.filter { if case .row = items[$0] { true } else { false } }
        guard chats.count > 3 else { return }
        items.swapAt(chats[1], chats[3])
        snapshot = ConversationSidebarSnapshot(drafts: shown.drafts, hiddenDraftCount: shown.hiddenDraftCount, items: items, hostStates: shown.hostStates)
    }
}
#endif
