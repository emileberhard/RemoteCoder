#if os(macOS)
import SwiftUI

struct ChatScreenChrome: ViewModifier {
    let workspace: ChatWorkspaceModel
    let screen: ChatScreenModel
    let onReturnToParent: () -> Void
    let onOpenConversations: (() -> Void)?
    let onChooseFolder: () -> Void
    let onNewChat: () -> Void
    let onNewChatInHome: () -> Void
    let onNewChatOnHost: (UUID) -> Void
    let isInspectorOpen: Bool
    let toggleInspector: () -> Void
    let isReviewingChanges: Bool
    let reviewChanges: () -> Void

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                HostAvailabilityLines(target: screen.target, lines: \.chat)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            .navigationTitle(title)
            .navigationSubtitle(subtitle)
            .toolbar(id: "chat") {
                ToolbarItem(id: "return-to-parent", placement: .navigation) { returnToParentButton }
                    .hidden(screen.agentParent == nil)
                ToolbarItem(id: "folder", placement: .primaryAction) { folderMenu }
                    .visibilityPriority(.low)
                ToolbarItem(id: "new-chat", placement: .primaryAction) { newChatMenu }
                    .visibilityPriority(.high)
                ToolbarItem(id: "stop", placement: .primaryAction) { stopButton }
                    .defaultCustomization(.hidden)
                ToolbarSpacer(.fixed, placement: .primaryAction)
                ToolbarItem(id: "changes", placement: .primaryAction) { changesButton }
                ToolbarItem(id: "inspector", placement: .primaryAction) { inspectorButton }
                    .visibilityPriority(.high)
            }
    }

    private var title: String {
        screen.openConversationTitle ?? "New Chat"
    }

    private var subtitle: String {
        guard let subagent = screen.subagentContext else { return "\(screen.target.hostDisplayName) · \(folderTitle)" }
        return subagent.parentTitle.map { "Subagent of \($0)" } ?? "Subagent"
    }

    private var folderTitle: String {
        guard let path = screen.conversationDirectory else { return screen.openThreadID == nil ? "Choose Folder" : "Unknown Folder" }
        let condensed = WorkingDirectoryPathFormatter.condensedPath(path, remoteHomePath: screen.target.remoteHomePath)
        return condensed == "~" ? "Home" : condensed
    }

    private var returnToParentButton: some View {
        Button("Back", systemImage: "chevron.backward", action: onReturnToParent)
            .help("Return to the parent conversation")
            .accessibilityLabel("Return to parent conversation")
            .accessibilityIdentifier("return-to-parent")
    }

    private var folderMenu: some View {
        let contextID = screen.currentConversationID
        let remoteHomePath = screen.target.remoteHomePath
        let favorites = workspace.favoriteFolders
        return AppMenu(trigger: .toolbarItem) {
            ForEach(favorites) { favorite in
                Button {
                    workspace.selectFavorite(favorite, from: screen, ifStillShowing: contextID)
                } label: {
                    Text(favorite.displayPath)
                    if favorite.showsHostLabel { Text(favorite.hostName) }
                }
            }
            if !favorites.isEmpty { Divider() }
            Button("Choose Folder…", action: onChooseFolder)
        } label: {
            Label("Working Folder", systemImage: "folder")
        } primaryAction: {
            onChooseFolder()
        }
        .help("Choose the working folder or open a favorite")
        .accessibilityValue(screen.conversationDirectory.map {
            WorkingDirectoryPathFormatter.displayPath($0, remoteHomePath: remoteHomePath)
        } ?? folderTitle)
        .accessibilityIdentifier("active-host")
    }

    private var stopButton: some View {
        let state = screen.composerStopState
        return Button("Stop", systemImage: "stop.fill") {
            if let turn = screen.composerStopState.readyTurn { screen.stopTurn(turn) }
        }
        .disabled(state.readyTurn == nil)
        .help("Stop the running turn")
        .accessibilityLabel(state == .stopping ? "Stopping" : "Stop")
        .accessibilityIdentifier("toolbar-stop")
    }

    private var newChatMenu: some View {
        AppMenu(trigger: .toolbarItem) {
            Button("New Chat in Home", action: onNewChatInHome)
            if workspace.hasMultipleHosts {
                Divider()
                ForEach(workspace.settings.hosts) { host in
                    Button("New Chat on \(host.displayName)") { onNewChatOnHost(host.id) }
                }
            }
        } label: {
            Label("New Chat", systemImage: "square.and.pencil")
        } primaryAction: {
            onNewChat()
        }
        .help("Start a new chat in this folder")
        .accessibilityIdentifier("new-chat")
    }

    private var changesButton: some View {
        let showing = isInspectorOpen && isReviewingChanges
        return Button("Changes", systemImage: "plus.forwardslash.minus", action: reviewChanges)
            .disabled(!screen.canReviewChanges)
            .help(showing ? "Hide the changes" : "Review changes made in this conversation")
            .accessibilityLabel(showing ? "Hide Changes" : "Review Changes")
            .accessibilityIdentifier("toolbar-review-changes")
    }

    private var inspectorButton: some View {
        Button("Inspector", systemImage: "sidebar.trailing", action: toggleInspector)
            .help(isInspectorOpen ? "Hide the inspector" : "Show the inspector")
            .accessibilityLabel(isInspectorOpen ? "Hide Inspector" : "Show Inspector")
            .accessibilityIdentifier("toggle-inspector")
    }
}
#endif
