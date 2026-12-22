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
}

struct PerformanceReplaySidebarPublisher: View {
    let window: ChatWindowModel
    let isPersistent: Bool
    let isOpen: () -> Bool
    let toggle: () -> Void
    let select: (ConversationAddress) -> ChatWorkspaceModel.ConversationSwitchOutcome
    let startNewChat: (UUID) -> Void
    @State private var owner = UUID()

    var body: some View {
        window.performanceSidebar = PerformanceReplaySidebarControl(owner: owner, isPersistent: isPersistent, isOpen: isOpen, toggle: toggle,
                                                                   select: select, startNewChat: startNewChat)
        return Color.clear.frame(width: 0, height: 0).onDisappear {
            if window.performanceSidebar?.owner == owner { window.performanceSidebar = nil }
        }
    }
}
#endif
