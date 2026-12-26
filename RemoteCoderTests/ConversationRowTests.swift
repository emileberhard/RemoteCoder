import Observation
import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

@MainActor
struct ConversationRowTests {
    @Test func aReadActionUsesTheUpdatedUnreadState() async throws {
        let address = ConversationAddress(hostID: UUID(), threadID: "chat")
        var markedRead: [ConversationAddress] = []
        let actions = ConversationHistoryActions(
            select: { _, _ in .unchanged }, openSearch: { _ in .unchanged }, askSearch: {},
            pin: { _ in }, rename: { _ in }, regenerateName: { _ in }, unpin: { _ in }, fork: { _ in },
            moveUnder: { _ in }, chooseInferenceProvider: { _ in }, markRead: { markedRead += $0 },
            markUnread: { _ in }, mute: { _ in }, unmute: { _ in }, settle: { _ in }, unsettle: { _ in },
            openDraft: { _ in }, discardDraft: { _ in }, startNew: { _ in }, showSettings: {}, focusComposer: {})
        let state = ReadState()
        let host = RowHost(address: address, actions: actions, state: state).environment(AppThemeStore())

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: host)
        window.show(controller)
        defer { window.close() }
        await layOut(controller.view, frames: 2)
        try #require(action("Mark as Unread", in: controller.view) != nil)

        state.isUnread = true
        await layOut(controller.view, frames: 2)
        let markRead = try #require(action("Mark as Read", in: controller.view))
        markRead.perform()
        #expect(markedRead == [address])
    }

    private func action(_ title: String, in view: UIView) -> ContextMenuItem? {
        if let anchor = view as? ScrollItemMenuAnchor<ConversationAddress>.AnchorView {
            return anchor.content.items.first { $0.title == title }
        }
        return view.subviews.lazy.compactMap { action(title, in: $0) }.first
    }

    private struct RowHost: View {
        let address: ConversationAddress
        let actions: ConversationHistoryActions
        let state: ReadState
        @State private var menu = ScrollItemContextMenu<ConversationAddress>()

        var body: some View {
            let row = ConversationSidebarRow(id: address.id, address: address, hostName: "Host", showsHostLabel: false,
                title: "Same title", preview: "", sidebarDate: .distantPast, dateLabel: "", ageLabel: "", workingDirectory: "",
                isPinned: false, isUnread: state.isUnread, isSelected: false, isLoading: false, activity: nil)
            return ScrollView {
                LazyVStack {
                    ForEach([row]) { row in
                        ConversationRow(row: row, actions: actions, contextMenu: menu, selection: nil,
                                        toggleSelection: {}, onSwipeChanged: { _, _ in })
                    }
                }
            }
            .swipeActionsContainer()
        }
    }
}

@MainActor @Observable
private final class ReadState {
    var isUnread = false
}
