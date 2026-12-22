import OSLog
import SwiftUI

/// Streaming content is observed here, not by the screen's drawer, controls and sheets.
struct ConversationTranscriptView: View {
    #if os(macOS)
    @Environment(\.transcriptSurfaceRetention) private var retainedSurfaces
    #else
    private var retainedSurfaces: TranscriptSurfaceRetention? { nil }
    #endif
    @Environment(AppThemeStore.self) private var themeStore
    let screen: ChatScreenModel
    let workspace: ChatWorkspaceModel
    let focus: ComposerFocus
    let actions: ChatScreenActions
    @Binding var statusPanel: StatusPanel?
    @State private var openURLAction: OpenURLAction
    @State private var agentOpener: AgentConversationOpener

    init(screen: ChatScreenModel, workspace: ChatWorkspaceModel, focus: ComposerFocus,
         actions: ChatScreenActions, statusPanel: Binding<StatusPanel?>) {
        self.screen = screen
        self.workspace = workspace
        self.focus = focus
        self.actions = actions
        _statusPanel = statusPanel
        _openURLAction = State(initialValue: Self.makeOpenURLAction(screen: screen, workspace: workspace))
        _agentOpener = State(initialValue: AgentConversationOpener(workspace: workspace, hostID: screen.hostID, action: { actions.selectConversation($0) }))
    }
    private let logger = AppLogger(category: "ChatScreen")

    private static func makeOpenURLAction(screen: ChatScreenModel, workspace: ChatWorkspaceModel) -> OpenURLAction {
        OpenURLAction { [weak screen, weak workspace] url in
            if let workspace, workspace.openDeepLink(url) { return .handled }
            return screen?.openFileURL(url, transition: nil, presentationScope: nil) ?? .discarded
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            HTMLVisualPreparationHost()
            transcript
                .tint(themeStore.theme.colors.accentTint)
                #if os(macOS)
                .id(transcriptIdentity)
                #endif
                #if os(macOS) && RC_PERF_HARNESS
                .environment(\.perfTranscriptAddress, screen.activeSessionID.map {
                    ConversationAddress(hostID: screen.hostID, threadID: $0)
                })
                #endif
            if screen.loadingTranscriptID != nil, screen.streamItems.isEmpty {
                LateContent { ProgressView().accessibilityLabel("Loading conversation") }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .id(transcriptIdentity)
            }
        }
        .background { GalleryPresentation(gallery: Bindable(screen).gallery) }
        .environment(\.openURL, openURLAction)
        .environment(\.agentConversationOpener, agentOpener)
        .htmlVisualEnvironment()
        .environment(\.htmlVisualCaptureAllowed, !screen.isCurrentConversationBusy)
        .environment(\.chatImageSource, ChatImageSource(screen: screen))
            .environment(\.htmlVisualSource, HTMLVisualSource(hostID: screen.hostID, documents: screen.htmlVisualDocuments,
                renderer: screen.htmlVisualRenderer, preparation: screen.htmlVisualPreparation))
            .environment(\.visualScreen, screen)
        .onChange(of: ObjectIdentifier(screen)) { [screen, workspace] _, _ in
            openURLAction = Self.makeOpenURLAction(screen: screen, workspace: workspace)
            agentOpener.hostID = screen.hostID
        }
        .onAppear {
            screen.markTranscriptFirstAppear()
        }
        .task(id: screen.changeSummary?.id) {
            screen.refreshChangeSummary()
        }
        #if os(iOS)
        .onChange(of: transcriptIdentity) { _, _ in
            focus.wrappedValue = false
        }
        #endif
        .onChange(of: transcriptIdentity, initial: true) { _, identity in
            logger.notice("transcript presents identity=\(identity)")
            statusPanel = nil
        }
        .onChange(of: hasAgents) { _, hasAgents in
            if !hasAgents, statusPanel == .agents { statusPanel = nil }
        }
        .onChange(of: screen.visuals.visuals.isEmpty) { _, isEmpty in
            if isEmpty, statusPanel == .visuals { statusPanel = nil }
        }
    }

    private var deliveryActions: MessageDeliveryActions {
        var sendNow: ((ChatMessage) -> Void)?
        if !screen.canSteerCurrentConversation {
            sendNow = { [screen] message in screen.sendQueuedMessageNow(message) }
        }
        return MessageDeliveryActions(sendNow: sendNow, edit: { [screen] message in screen.editQueuedMessage(message) },
                                      remove: { [screen] message in screen.removeMessage(message) })
    }

    private var transcript: some View {
        ChatTranscriptView(
            conversation: screen.openAddress,
            items: screen.presentedTranscriptItems,
            readingPosition: screen.transcriptReadingPosition,
            rowPresentations: screen.transcriptRowPresentations,
            readingScope: screen.transcriptSurfaceID,
            retainedSurfaces: retainedSurfaces?.scope(owner: screen.transcriptSurfaceID),
            renderedMessages: screen.target.renderedMessages,
            forkBoundaries: screen.forkBoundaries,
            editBases: screen.editBases,
            scrollToRow: screen.pendingTranscriptRequest,
            onFork: { message in
                Task {
                    await screen.forkConversation(from: message)
                }
            },
            onEditAsFork: actions.editAsFork,
            countChanges: screen.changeSummary.flatMap { summary in
                summary.offersViews ? ChangesStartAction(startTurnID: summary.startTurnID,
                                                         select: { [screen] in screen.countChanges(from: $0) }) : nil
            },
            deliveryActions: deliveryActions,
            onToggleTimeline: { jobID in
                #if os(iOS)
                actions.dismissComposerFocus()
                #endif
                screen.toggleTimeline(jobID: jobID)
            },
            questionCard: { ConversationQuestionView(screen: screen, prompt: $0) },
            onRefreshCompaction: screen.refreshCompactionStatus,
            onBackgroundTap: actions.dismissComposerFocus,
            historyEdgeStatus: screen.historyEdgeStatus,
            canPrefetchOlderHistory: screen.canPrefetchOlderHistory,
            canLoadHistory: screen.historyReadTarget != nil,
            onLoadHistory: screen.historyEdges.load,
            onShowLatest: screen.historyEdges.showLatest,
            onFirstContent: screen.markTranscriptFirstAppear,
            bottomBar: statusPills
        )
    }

    private var hasAgents: Bool { (screen.conversationAgents?.roster.count ?? 0) > 0 }

    private var statusPills: ConversationStatusPills? {
        let changes = screen.changeSummary.flatMap { $0.isVisible ? $0 : nil }
        let agents = hasAgents ? screen.conversationAgents : nil
        let visuals = screen.visuals
        guard changes != nil || agents != nil || !visuals.visuals.isEmpty else { return nil }
        return ConversationStatusPills(changes: changes, agents: agents, visuals: visuals, workspace: workspace,
                                       panel: $statusPanel, onReviewChanges: actions.reviewChanges, onOpenAgent: { [actions] in actions.selectConversation($0) },
                                       onOpenVisual: { [screen] title, source in screen.openLatestVisual(titled: title, from: source) })
    }

    private var transcriptIdentity: String {
        "\(screen.hostID.uuidString)|\(screen.transcriptIdentity)"
    }
}
