#if os(macOS)
import SwiftUI

struct ChatScreenChrome: ViewModifier {
    enum Destination {
        case host(UUID)
        case home
        case favorite(FavoriteFolder)
    }

    let workspace: ChatWorkspaceModel
    let screen: ChatScreenModel
    let onReturnToParent: () -> Void
    let onChooseFolder: () -> Void
    let newChat: (Destination) -> Void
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
                ToolbarItem(id: "new-chat", placement: .primaryAction) { newChatMenu }
                    .visibilityPriority(.high)
                ToolbarItem(id: "folder", placement: .primaryAction) { folderButton }
                    .defaultCustomization(.hidden)
                ToolbarItem(id: "stop", placement: .primaryAction) { stopButton }
                    .defaultCustomization(.hidden)
                ToolbarSpacer(.fixed, placement: .primaryAction)
                ToolbarItem(id: "changes", placement: .primaryAction) { changesButton }
                    .visibilityPriority(.low)
                ToolbarSpacer(.fixed, placement: .primaryAction)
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

    private var folderButton: some View {
        Button("Choose Folder…", systemImage: "folder", action: onChooseFolder)
            .help("Choose a working folder")
            .accessibilityValue(folderTitle)
            .accessibilityIdentifier("choose-folder")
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
        let favorites = workspace.favoriteFolders
        return AppMenu(trigger: .toolbarItem) {
            Button("Choose Folder…", systemImage: "folder", action: onChooseFolder)
            Button("New Chat in Home Folder", systemImage: "house") { newChat(.home) }
            if !favorites.isEmpty {
                Section("Favorites") {
                    ForEach(favorites) { folder in
                        Button { newChat(.favorite(folder)) } label: {
                            Label(folder.title, systemImage: "folder")
                            Text(folder.showsHostLabel ? "\(folder.hostName) · \(folder.displayPath)" : folder.displayPath)
                        }
                    }
                }
            }
            if workspace.hasMultipleHosts {
                Section("New Chat On") {
                    ForEach(workspace.settings.hosts) { host in
                        Button(host.displayName, systemImage: "desktopcomputer") { newChat(.host(host.id)) }
                    }
                }
            }
        } label: {
            Label("New Chat", systemImage: "square.and.pencil")
                .labelStyle(.titleAndIcon)
        } primaryAction: {
            newChat(.host(screen.hostID))
        }
        .help("Start a new chat, or choose a folder or host")
        .accessibilityIdentifier("new-chat")
    }

    private var changesButton: some View {
        let showing = isInspectorOpen && isReviewingChanges
        return Toggle("Changes", isOn: Binding(
            get: { showing },
            set: { if $0 != showing { reviewChanges() } }
        ))
            .toggleStyle(.button)
            .disabled(!screen.canReviewChanges)
            .help(showing ? "Hide the changes" : "Review changes made in this conversation")
            .accessibilityLabel(showing ? "Hide Changes" : "Review Changes")
            .accessibilityIdentifier("toolbar-review-changes")
    }

    private var inspectorButton: some View {
        Toggle("Inspector", systemImage: "sidebar.trailing", isOn: Binding(
            get: { isInspectorOpen },
            set: { if $0 != isInspectorOpen { toggleInspector() } }
        ))
        .toggleStyle(.button)
        .help(isInspectorOpen ? "Hide the inspector" : "Show the inspector")
        .accessibilityIdentifier("toggle-inspector")
    }
}
#endif
