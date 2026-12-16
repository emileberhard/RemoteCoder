import OSLog
import SwiftUI

struct ChatOpeningEvent: Equatable {
    let event: ExternalEvent
    let generation: UUID

    @MainActor
    func performIfCurrent(in window: ChatWindowModel, navigationGeneration: UUID, perform: (ExternalEvent) -> Void) {
        guard window.isAttached, generation == navigationGeneration else { return }
        perform(event)
    }
}

struct ChatRootView: View {
    var workspace: ChatWorkspaceModel
    @State private var openingEvent: ChatOpeningEvent?
    @State private var eventPreparation: (id: UUID, task: Task<Void, Never>)?
    @State private var eventError: String?
    @State private var eventPresenter = ChatScreenEvents()
    @State private var window: ChatWindowModel?
    @State private var composerSafeAreaOverlap: CGFloat = 0
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let failure = workspace.draftRetirementFailure(for: window?.selectedTarget)
        ZStack {
            if let window, let screen = window.selectedScreen {
                ChatScreen(
                    workspace: workspace, window: window, screen: screen, openingEvent: $openingEvent, eventPresenter: eventPresenter,
                    composerSafeAreaOverlap: workspace.accountMigrationIssue == nil && failure == nil ? composerSafeAreaOverlap : 0
                )
            } else if let failure, failure.target == window?.selectedTarget {
                draftFailureNotice(failure)
            } else if workspace.selectedHost != nil {
                ProgressView("Loading workspace…")
            } else {
                GatewayHostsSettings(settings: workspace.settings, workspace: workspace) { hosts in
                    NavigationStack {
                        Form { hosts }
                            .navigationTitle("Gateway configuration")
                    }
                }
            }
        }
        .background { CompletionNotificationOverlay(workspace: workspace) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let issue = workspace.accountMigrationIssue {
                Text(issue).scaledFont(.footnote).foregroundStyle(.red).padding()
            }
            if let failure, window?.selectedScreen != nil || failure.target != window?.selectedTarget {
                draftFailureNotice(failure)
            }
        }
        #if os(iOS)
        .modifier(ChatLayoutObservation(context: ChatLayoutContext(window: window)))
        .onGeometryChange(for: CGFloat.self, of: { min(ComposerMetrics.restingSafeAreaOverlap, $0.safeAreaInsets.bottom) }) {
            composerSafeAreaOverlap = $0
        }
        #endif
        .background {
            if let window {
                Color.clear.frame(width: 0, height: 0)
                    .onAppear {
                        registerWithEventRouter(window)
                    }
                    .modifier(WindowActivity(workspace: workspace, window: window))
            }
        }
        .onAppear {
            if window == nil {
                window = workspace.attachMainWindow()
            }
        }
        .onDisappear {
            eventPreparation?.task.cancel()
            eventPreparation = nil
            eventPresenter.clear()
            guard let attached = window else { return }
            window = nil
            workspace.detachWindow(attached)
        }
        .alert(workspace.notificationRoutingError == nil ? "Conversations" : "Notifications", isPresented: Binding(
            get: { workspace.notificationRoutingError != nil || workspace.externalEventError != nil || eventError != nil },
            set: {
                if !$0 {
                    if workspace.notificationRoutingError != nil { workspace.notificationRoutingError = nil }
                    else if workspace.externalEventError != nil { workspace.externalEventError = nil }
                    else { eventError = nil }
                }
            }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(workspace.notificationRoutingError ?? workspace.externalEventError ?? eventError ?? "")
        }
        .onChange(of: workspace.settings.activeHostID) { _, _ in
            // Settings can also change the selection; the workspace only
            // changes which model is visible, never a model's destination.
            workspace.syncSelection()
        }
        .onChange(of: workspace.settings.hosts) { _, _ in workspace.reconcileHosts() }
        .onOpenURL { url in
            _ = workspace.openDeepLink(url)
        }
    }

    private func registerWithEventRouter(_ window: ChatWindowModel) {
        workspace.events.register(id: window.id) { event in
            perform(event, in: window)
        }
    }

    private func perform(_ event: ExternalEvent, in window: ChatWindowModel) {
        eventPreparation?.task.cancel()
        eventPreparation = nil
        eventError = nil
        workspace.externalEventError = nil
        openingEvent = nil
        guard window.isAttached, !workspace.isQuiescing else { return }
        if workspace.keyWindow === window { workspace.supersedePendingNavigation() }
        let admittedGeneration = workspace.navigationGeneration
        switch event {
        case .completionNotificationTap: break
        case .quickAction, .presentVoiceCall, .openConversation, .newConversation, .sharedItems:
            if let screen = window.selectedScreen, let perform = eventPresenter.handler(for: screen) {
                perform(event)
                return
            }
            if window.selectedScreen != nil {
                openingEvent = ChatOpeningEvent(event: event, generation: admittedGeneration)
                return
            }
        }
        let id = UUID()
        let attachmentGeneration = window.attachmentGeneration
        let task = Task { @MainActor in
            defer { if eventPreparation?.id == id { eventPreparation = nil } }
            guard !Task.isCancelled, eventPreparation?.id == id, window.isAttached,
                  window.attachmentGeneration == attachmentGeneration,
                  workspace.navigationGeneration == admittedGeneration else { return }
            do {
                if case .completionNotificationTap(let payload) = event {
                    await workspace.handleCompletionNotificationTap(payloadJSON: payload, in: window)
                } else {
                    try await workspace.prepareWindowForExternalEvent(event, in: window, admittedGeneration: admittedGeneration)
                    try Task.checkCancellation()
                    guard eventPreparation?.id == id, window.isAttached,
                          window.attachmentGeneration == attachmentGeneration,
                          workspace.navigationGeneration == admittedGeneration else { throw CancellationError() }
                    openingEvent = ChatOpeningEvent(event: event, generation: admittedGeneration)
                }
            } catch is CancellationError {
                if eventPreparation?.id == id { openingEvent = nil }
            } catch {
                guard !Task.isCancelled, eventPreparation?.id == id else { return }
                openingEvent = nil
                eventError = error.localizedDescription
            }
        }
        eventPreparation = (id, task)
    }

    private func draftFailureNotice(_ failure: (target: ExecutionTarget, message: String)) -> some View {
        ComposerDraftFailureNotice(message: failure.message, retry: {
            workspace.retryDraftRetirement(failure.target)
        })
        .disabled(workspace.isRetryingDraftRetirement(failure.target))
    }
}

@MainActor
private final class ChatScreenEvents {
    private var presentation: (screen: ObjectIdentifier, perform: @MainActor (ExternalEvent) -> Void)?

    func install(for screen: ChatScreenModel, perform: @escaping @MainActor (ExternalEvent) -> Void) {
        presentation = (ObjectIdentifier(screen), perform)
    }

    func handler(for screen: ChatScreenModel) -> (@MainActor (ExternalEvent) -> Void)? {
        guard presentation?.screen == ObjectIdentifier(screen) else { return nil }
        return presentation?.perform
    }

    func remove(_ screen: ChatScreenModel) {
        if presentation?.screen == ObjectIdentifier(screen) { presentation = nil }
    }

    func clear() { presentation = nil }
}

private struct ChatScreen: View {
    @Bindable var workspace: ChatWorkspaceModel
    let window: ChatWindowModel
    @Bindable var screen: ChatScreenModel
    @Binding var openingEvent: ChatOpeningEvent?
    weak var eventPresenter: ChatScreenEvents?
    let composerSafeAreaOverlap: CGFloat
    @Namespace private var chromeNamespace
    @Namespace private var composerNS
    #if os(iOS)
    @State private var inputFocused = false
    #else
    @FocusState private var inputFocused: Bool
    #endif
    @State private var showDirectoryPicker = false
    @State private var composerPresentations = ComposerPresentations()
    #if os(iOS)
    @State private var showSettings = false
    #else
    @Environment(\.openSettings) private var openSettings
    #endif
    @State private var statusPanel: StatusPanel?
    #if os(macOS)
    @SceneStorage("chat.inspectorContent") private var inspectorContent: ConversationInspectorContent?
    #endif
    @State private var reviews = ReviewPresentation()
    private var changeReview: ChangeReviewModel? { reviews.model }
    #if os(iOS)
    @State private var isReviewingChanges = false
    private let isInspectorPresented = false
    #else
    private var isInspectorPresented: Bool {
        get { inspectorContent != nil || screen.viewer.presented != nil }
        nonmutating set {
            if newValue {
                if inspectorContent == nil { inspectorContent = .details }
            } else {
                inspectorContent = nil
                screen.closeVisual()
            }
        }
    }
    private var isReviewingChanges: Bool {
        get { inspectorContent == .changeReview && screen.viewer.presented == nil }
        nonmutating set {
            if newValue {
                screen.closeVisual()
                inspectorContent = .changeReview
            } else if inspectorContent == .changeReview {
                inspectorContent = nil
            }
        }
    }
    #endif
    #if os(iOS)
    @State private var voiceModeEntry: VoiceModeEntry?
    #endif
    @State private var isWindowVisible = true
    @State private var chatVisibility = SurfaceVisibilityState(isVisible: true)
    @State private var presentedQuestion: QuestionAddress?
    /// A question the transcript should reveal once its row or pending preview arrives.
    @State private var awaitedQuestionItemID: String?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #if os(iOS)
    @Environment(\.chatLayoutRecorder) private var layoutRecorder
    #endif
    @Environment(HostStore.self) private var gatewaySettings
    @Environment(AppThemeStore.self) private var themeStore

    // Drawer state
    @State private var drawerPresentation = DrawerPresentation(isOpen: false)
    @State private var viewID = String(UUID().uuidString.prefix(6))
    @State private var displayedSidebar: ConversationSidebarSnapshot?
    @State private var drawerLayout: ConversationDrawerLayout?
    @State private var drawerNotice: DrawerNotice?
    @State private var find = TranscriptFind()
    @State private var commandPalette: CommandPaletteCatalog?
    @State private var renamingChat: ChatRenameRequest?
    @State private var fileImportRequest = 0
    private let logger = AppLogger(category: "ChatScreen")

    private struct HistoryDrawerState: Equatable {
        let isOpen: Bool
        let overlaysTranscript: Bool
    }

    var body: some View {
        eventPresenter?.install(for: screen, perform: perform)
        let surface = ChatSidebarContainer(
            isPersistent: usesPersistentSidebar,
            presentation: drawerPresentation
        ) {
            mainChatSurface
        } sidebar: {
            historyDrawer
        }
        #if os(macOS)
        .defaultFocus($inputFocused, true)
        #endif
        .modifier(conversationDetails)
        .overlay { HostEdgeGlow(target: screen.target) }
        .overlay {
            if let commandPalette {
                CommandPalette(catalog: commandPalette, dismiss: { self.commandPalette = nil })
            }
        }
        .chatRenamePrompt($renamingChat, workspace: workspace)
        #if os(iOS)
        .reasoningPickerOverlay()
        #endif
        .directoryQuickSwitchOverlay(isEnabled: !isHistoryCovering && !showDirectoryPicker && !isShowingSettingsSheet && !isVoiceModePresented)
        .onChange(of: blocksComposerFocus) { _, blocked in
            if blocked { window.cancelComposerFocus() }
        }
        .onChange(of: screen.acceptsConversationInput) { _, acceptsInput in
            if !acceptsInput { composerPresentations.dismiss() }
        }
        .onChange(of: reviews.request?.id) { _, _ in
            guard let request = reviews.request else { return }
            reviews.request = nil
            guard screen.hostID == request.hostID, screen.activeSessionID == request.edits.threadID,
                  let directory = screen.workingDirectory else { return }
            dismissComposerFocus()
            showChangeReview(of: directory, reply: request)
        }
        .onChange(of: screen.workingDirectory) { followChangeReview() }
        .onChange(of: screen.activeSessionID) { followChangeReview() }
        .onChange(of: ObjectIdentifier(screen.target.gatewayClient)) { followChangeReview() }
        #if os(macOS)
        .background {
            ChatWindowActionsPublisher(
                workspace: workspace,
                window: window,
                screen: screen,
                find: find,
                drawerLayout: drawerLayout,
                isSidebarOpen: drawerPresentation.isOpen,
                isInspectorOpen: isInspectorPresented,
                isReviewingChanges: isReviewingChanges,
                newChat: { openNewChatWithKeyboard() },
                newChatInHomeFolder: openNewChatInHomeFolder,
                newChatOnHost: startNewChat(onHostID:),
                toggleSidebar: toggleHistory,
                toggleInspector: toggleInspector,
                reviewChanges: reviewChanges,
                focusComposer: { inputFocused = true },
                chooseFolder: openDirectoryPickerFromHeader,
                returnToParent: returnToAgentParent,
                selectConversation: { selectConversation($0) },
                fork: forkConversation,
                renameChat: { renamingChat = ChatRenameRequest(address: $0, title: screen.openConversationTitle) },
                regenerateName: { address in
                    workspace.regenerateTitle(at: address) { screen.present(.conversation("Could not regenerate name: \($0)")) }
                },
                toggleAgents: toggleAgents,
                attachFile: { fileImportRequest += 1 },
                toggleCommandPalette: { actions in
                    commandPalette = commandPalette == nil ? CommandPaletteCatalog(actions: actions) : nil
                }
            )
        }
        #endif
        #if RC_PERF_HARNESS
        .background {
            PerformanceReplaySidebarPublisher(window: window, isOpen: { drawerPresentation.isOpen }, toggle: toggleHistory, select: { selectConversation($0) })
        }
        #endif
        return surface
        .onChange(of: usesPersistentSidebar, initial: true) { _, persistent in drawerPresentation.isOpen = persistent }
        .onAppear {
            VoiceModeDiagnostics.log("chat screen appeared")
            #if os(iOS)
            layoutRecorder?.drawerChanged(drawerPresentation.isOpen)
            #endif
        }
        .onChange(of: ObjectIdentifier(screen), initial: true) { _, _ in
            logger.notice("chat screen presents view=\(viewID) window=\(window.logID) target=\(screen.executionTarget.id) thread=\(screen.activeSessionID ?? "none")")
        }
        .background {
            ChatNavigationKeys { key in
                guard !blocksChatNavigation, !(isHistorySettledOpen && window.search.isActive) else { return false }
                let visible = isHistorySettledOpen ? displayedSidebar : nil
                let snapshot = visible ?? workspace.sidebarSnapshot(arrangedBy: .live(at: .now), in: window)
                if let address = key.destination(from: screen.openAddress, in: snapshot.items) {
                    selectConversation(address)
                }
                return true
            }
            .frame(width: 0, height: 0)
        }
        .modifier(WindowVisibility(isVisible: $isWindowVisible))
        .onChange(of: isWindowVisible, initial: true) { _, visible in
            workspace.setWindowVisible(window, isVisible: visible)
        }
        .onChange(of: isChatSurfaceVisible, initial: true) { _, visible in chatVisibility.isVisible = visible }
        .onDisappear {
            window.cancelComposerFocus()
            eventPresenter?.remove(screen)
        }
        .task(id: scenePhase == .active ? openingEvent : nil) {
            guard scenePhase == .active, let event = openingEvent else { return }
            openingEvent = nil
            event.performIfCurrent(in: window, navigationGeneration: workspace.navigationGeneration, perform: perform)
        }
        .modifier(DrawerOpenChange(presentation: drawerPresentation, action: drawerOpenChanged))
        .task(id: HistoryDrawerState(isOpen: isHistorySettledOpen, overlaysTranscript: !usesPersistentSidebar)) {
            workspace.setHistoryDrawerOpen(isHistorySettledOpen, overlaysTranscript: !usesPersistentSidebar, in: window)
        }
        .background {
            ConversationAgentsProbe(screen: screen, isPaused: scenePhase != .active)
        }
        #if os(iOS)
        .sheet(isPresented: $showSettings) {
            SettingsView(workspace: workspace)
                .chatPresentationDiagnostics("sheet-settings")
        }
        #endif
        .environment(\.chromeTransitionNamespace, chromeNamespace)
    }

    private func perform(_ event: ExternalEvent) {
        switch event {
        case .quickAction(let request):
            switch request.action {
            case .newChat:
                openNewChatInHomeFolder()
            case .voiceChat:
                #if os(iOS)
                VoiceModeDiagnostics.log("voice request routing")
                openVoiceChat(
                    startsFreshChat: request.startsFreshVoiceChat,
                    configuration: request.voiceConfiguration
                )
                #endif
            }
        #if os(iOS)
        case .presentVoiceCall(let callID):
            presentVoiceCall(callID)
        #else
        case .presentVoiceCall:
            break
        #endif
        case .openConversation(let address, let opening, let draft):
            selectConversation(address, opening: opening, draft: draft)
        case .newConversation(let hostID, let directory, let draft):
            guard !workspace.refusesSwitchWhileDictating else { return presentDictationRefusal() }
            dismissNewChatOverlays()
            workspace.openNewConversation(on: hostID, directory: directory, draft: draftInsertion(draft), in: window)
        case .sharedItems(let id):
            openNewChatWithKeyboard()?.receiveSharedItems(id)
        case .completionNotificationTap(let payloadJSON):
            Task { await workspace.handleCompletionNotificationTap(payloadJSON: payloadJSON, in: window) }
        }
    }

    private func openNewChatInHomeFolder() {
        guard let destination = openNewChatWithKeyboard() else { return }
        Task { await destination.updateWorkingDirectoryToRemoteHome() }
    }

    private func dismissNewChatOverlays() {
        closeHistoryDrawer()
        #if os(iOS)
        composerPresentations.camera = nil
        voiceModeEntry = nil
        #endif
        showDirectoryPicker = false
        closeSettingsSheet()
    }

    @discardableResult
    private func openNewChatWithKeyboard() -> ChatScreenModel? {
        dismissNewChatOverlays()
        guard let destination = workspace.startNewConversation(onHostID: screen.hostID, in: window) else { return nil }

        // If we were in voice mode, give the cover a moment to dismiss before focusing.
        window.requestComposerFocus(for: destination) {
            guard !blocksComposerFocus else { return }
            inputFocused = true
        }
        return destination
    }

    #if os(iOS)
    /// The audio route and the system conversation are device-wide, so the voice
    /// surface always belongs to the host whose thread the live call is bound to.
    /// Only when no call is up does it follow the sidebar selection.
    private var voiceScreen: ChatScreenModel {
        workspace.voiceCallOwner ?? screen
    }

    private func openVoiceChat(startsFreshChat: Bool, configuration: RemoteCoderVoiceConfiguration? = nil) {
        VoiceModeDiagnostics.log("voice open started fresh=\(startsFreshChat)")
        closeHistoryDrawer()
        showDirectoryPicker = false
        showSettings = false

        dismissComposerFocus()
        let selected = screen
        Task { @MainActor in
            do {
                guard try await workspace.prepareVoiceCall(
                    from: selected, startsFreshChat: startsFreshChat, configuration: configuration
                ) != nil else { return }
            } catch {
                (workspace.selectedScreen ?? selected).present(.conversation(error.localizedDescription))
                return
            }
            voiceModeEntry = .startCall
            VoiceModeDiagnostics.log("voice cover requested")
        }
    }

    private func presentVoiceCall(_ callID: UUID) {
        guard workspace.selectLiveVoiceCall(callID) else {
            VoiceModeDiagnostics.log("voice call presentation dropped call=\(callID)")
            return
        }
        closeHistoryDrawer()
        showDirectoryPicker = false
        showSettings = false
        dismissComposerFocus()
        voiceModeEntry = .presentCall(callID)
        VoiceModeDiagnostics.log("voice cover requested call=\(callID)")
    }
    #endif

    private var voiceModeOpener: (() -> Void)? {
        #if os(iOS)
        let supportsVoice = screen.openThreadID.map { screen.target.supports(.voice, threadID: $0) }
            ?? screen.target.supports(.voice, provider: screen.currentAgentProvider)
        guard supportsVoice else { return nil }
        return { openVoiceChat(startsFreshChat: false) }
        #else
        return nil
        #endif
    }

    private var mainChatSurface: some View {
        Group {
            chatTranscript
                #if os(iOS)
                .appFullScreenCover(item: Binding(get: { screen.viewer.presented },
                                                  set: { if $0 == nil { screen.closeVisual() } })) { presented in
                    VisualViewerCover(screen: screen, opened: presented, composer: visualViewerComposer)
                }
                #endif
                .environment(\.surfaceVisibility, SurfaceVisibility(chatVisibility))
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    chatComposerInset.environment(\.surfaceVisibility, SurfaceVisibility(chatVisibility))
                }
                .composerAttachmentDrop(screen: screen)
                .modifier(ChatScreenChrome(
                    workspace: workspace,
                    screen: screen,
                    onReturnToParent: returnToAgentParent,
                    onOpenConversations: usesPersistentSidebar ? nil : {
                        dismissComposerFocus()
                        drawerPresentation.isOpen = true
                    },
                    onChooseFolder: openDirectoryPickerFromHeader,
                    onNewChatInHome: startNewChatInHome,
                    onNewChatOnHost: startNewChat(onHostID:),
                    isInspectorOpen: isInspectorPresented,
                    toggleInspector: toggleInspector,
                    isReviewingChanges: isReviewingChanges,
                    reviewChanges: reviewChanges
                ))
                .background { chatBackground }
            .modifier(HostFilePresentation(opener: screen.target.fileOpener, isBlocked: blocksFilePresentation, scope: nil))
            .modifier(ChatScreenPresentations(
                workspace: workspace, screen: screen,
                presentedQuestion: $presentedQuestion, showDirectoryPicker: $showDirectoryPicker))
            .modifier(ChatScreenAlerts(screen: screen, isBlocked: isVisualViewerPresented || screen.gallery != nil))
            .onChange(of: screen.questionFocusRequest, initial: true) { _, request in
                guard let request else { return }
                screen.clearQuestionFocusRequest()
                awaitedQuestionItemID = request.itemID
                if let address = screen.questionAddress(itemID: request.itemID) {
                    Task { await screen.refreshQuestion(address) }
                }
                revealAwaitedQuestionIfPossible()
            }
            .onChange(of: awaitedQuestion) { _, _ in revealAwaitedQuestionIfPossible() }
            .onChange(of: isVoiceModePresented) { _, presented in
                if presented {
                    dismissComposerFocus()
                }
            }
        }
        #if os(iOS)
        .onChange(of: screen.viewer.presented?.id) { _, visual in
            guard visual != nil else { return }
            dismissComposerFocus()
            if statusPanel == .visuals {
                withTransaction(\.disablesAnimations, true) { statusPanel = nil }
            }
        }
        .fullScreenCover(item: $voiceModeEntry) { entry in
            VoiceModeView(screen: voiceScreen, entry: entry, isPresented: Binding(
                get: { voiceModeEntry != nil },
                set: { if !$0 { voiceModeEntry = nil } }
            ))
            .navigationTransition(.zoom(sourceID: "voice-mode", in: composerNS))
            .chatPresentationDiagnostics("cover-voice-mode")
        }
        #endif
    }

    private var chatBackground: some View {
        ThemedAppBackground()
    }

    #if os(iOS)
    private var visualViewerComposer: VisualViewerCover.Composer {
        VisualViewerCover.Composer(
            modelOptions: workspace.modelOptions(for: screen),
            onSelectModel: { workspace.selectModel($0) },
            onSend: workspace.send,
            onQueue: workspace.queue,
            onCancelFocus: window.cancelComposerFocus,
            onOpenPendingQuestion: {
                guard let prompt = screen.pendingQuestion else { return }
                screen.closeVisual()
                reveal(question: prompt)
            })
    }
    #endif

    private var isVisualViewerPresented: Bool {
        #if os(iOS)
        screen.viewer.presented != nil
        #else
        false
        #endif
    }

    private var chatTranscript: some View {
        ConversationTranscriptView(screen: screen, workspace: workspace, focus: $inputFocused,
                                   onDismissComposerFocus: dismissComposerFocus, statusPanel: $statusPanel,
                                   onOpenAgent: { _ = selectConversation($0) }, onReviewChanges: reviewChanges,
                                   onEditAsFork: editAsFork)
            .environment(\.reviewPresentation, reviews)
            .background { TranscriptSearchFindReceiver(find: find, screen: screen) }
            #if os(macOS)
            .safeAreaInset(edge: .top, spacing: 0) {
                if find.isPresented { TranscriptFindBar(find: find, screen: screen) }
            }
            #else
            .overlay(alignment: .topTrailing) {
                if find.isPresented {
                    TranscriptFindBar(find: find, screen: screen)
                        .padding(12)
                }
            }
            #endif
    }

    private var conversationDetails: ConversationDetailsPresentation {
        #if os(macOS)
        ConversationDetailsPresentation(workspace: workspace, screen: screen,
            inspector: Binding(get: { screen.viewer.presented == nil ? inspectorContent : .visual },
                set: { value in
                    inspectorContent = value
                    if value != .visual { screen.closeVisual() }
                }), changeReview: changeReview, onAddReviewComments: addReviewComments)
        #else
        ConversationDetailsPresentation(screen: screen, changeReview: changeReview,
            isReviewingChanges: $isReviewingChanges, onAddReviewComments: addReviewComments)
        #endif
    }

    private var chatComposerInset: some View {
        VStack(spacing: 6) {
            if screen.acceptsConversationInput {
                if let source = screen.shownDraftForkSource {
                    Button {
                        selectConversation(source)
                    } label: {
                        Label("Fork draft", systemImage: "arrow.triangle.branch")
                            .scaledFont(.footnote.weight(.medium))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 30)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(ResponsiveButtonStyle(feedback: .iconPress, pressedScale: 0.96, pressedOpacity: 0.9))
                    .appGlass(in: .capsule)
                    .tooltip("Open the original conversation")
                    .accessibilityHint("Opens the original conversation")
                }
                ChatComposerView(
                    screen: screen,
                    focus: $inputFocused,
                    presentations: composerPresentations,
                    onCancelComposerFocus: window.cancelComposerFocus,
                    onOpenVoiceMode: voiceModeOpener,
                    namespace: composerNS,
                    showsSettings: true,
                    onOpenPendingQuestion: {
                        guard let prompt = screen.pendingQuestion else { return }
                        reveal(question: prompt)
                    },
                    modelOptions: workspace.modelOptions(for: screen),
                    onSelectModel: { workspace.selectModel($0) },
                    onSend: workspace.send,
                    onQueue: workspace.queue,
                    fileImportRequest: fileImportRequest
                )
            } else if screen.activeConversation?.acceptsDirectInput == false {
                SubagentControls(screen: screen, workspace: workspace, onViewQuestion: reveal(question:),
                                 onAskParent: askAgentParent(at:))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        #if os(macOS)
        .padding(.bottom, 8)
        #else
        .padding(.bottom, inputFocused ? 8 : -composerSafeAreaOverlap)
        #endif
        .scaledFrame(maxWidth: ReadableContentWidth.composer)
        .frame(maxWidth: .infinity, alignment: .center)
        #if os(iOS)
        .chatLayoutDiagnostics("composer")
        #endif
    }

    /// Scrolls to the loaded card, or opens the same card in a sheet when its page is not loaded.
    private func reveal(question prompt: QuestionPrompt) {
        let rowID = ChatStreamItem.questionRowID(itemID: prompt.itemID)
        if screen.streamItems.contains(where: { $0.id == rowID }) {
            dismissComposerFocus()
            screen.revealTranscriptRow(rowID)
        } else {
            showDirectoryPicker = false
            closeSettingsSheet()
            presentedQuestion = screen.questionAddress(itemID: prompt.itemID)
        }
    }

    // An idle question router must not observe the entire streaming transcript.
    private var awaitedQuestion: QuestionPrompt? {
        guard let itemID = awaitedQuestionItemID else { return nil }
        let rowID = ChatStreamItem.questionRowID(itemID: itemID)
        if let row = screen.streamItems.first(where: { $0.id == rowID }), case .question(let prompt) = row {
            return prompt
        }
        return screen.questionPrompts[itemID]
    }

    private func revealAwaitedQuestionIfPossible() {
        guard let prompt = awaitedQuestion else { return }
        awaitedQuestionItemID = nil
        reveal(question: prompt)
    }

    private var isShowingSettingsSheet: Bool {
        #if os(iOS)
        showSettings
        #else
        false
        #endif
    }

    private func closeSettingsSheet() {
        #if os(iOS)
        showSettings = false
        #endif
    }

    private var blocksFilePresentation: Bool {
        isHistoryCovering || blocksFilePresentationOutsideDrawer
    }

    private var blocksFilePresentationOutsideDrawer: Bool {
        screen.gallery != nil || showDirectoryPicker || isShowingSettingsSheet || isVoiceModePresented || isCameraPresented || presentedQuestion != nil
            || screen.target.fileImports.errorMessage != nil || screen.alert?.message != nil
    }

    private var blocksComposerFocus: Bool {
        isHistoryCovering || blocksChatNavigation
    }

    private var blocksChatNavigation: Bool {
        blocksFilePresentationOutsideDrawer || renamingChat != nil
            || isReviewingChangesSheet
            || commandPalette != nil || screen.target.voiceError != nil || composerPresentations.blocksFocus
            || isVisualViewerPresented
    }

    private var isVoiceModePresented: Bool {
        #if os(iOS)
        voiceModeEntry != nil
        #else
        false
        #endif
    }

    private var isCameraPresented: Bool {
        #if os(iOS)
        composerPresentations.camera != nil
        #else
        false
        #endif
    }

    private func toggleAgents() {
        dismissComposerFocus()
        statusPanel = statusPanel == .agents ? nil : .agents
    }

    private func returnToAgentParent() {
        guard let parent = screen.agentParent else { return }
        _ = selectConversation(parent)
    }

    private func askAgentParent(at target: ConversationAddress) {
        guard let request = screen.subagentContext?.parentRequest else { return }
        selectConversation(target, draft: request)
    }

    private func drawerOpenChanged(_ open: Bool) {
        logger.notice("drawer state open=\(open) view=\(viewID) window=\(window.logID)")
        #if os(iOS)
        layoutRecorder?.drawerChanged(open)
        #endif
        if open {
            dismissComposerFocus()
            window.collapseDrawerReveals()
        }
    }

    private func dismissComposerFocus() {
        window.cancelComposerFocus()
        inputFocused = false
    }

    private var historyDrawer: some View {
        ConversationHistoryView(
            workspace: workspace,
            window: window,
            presentation: drawerPresentation,
            isVisible: isWindowVisible && isHistorySettledOpen && !isVoiceModePresented,
            layout: $drawerLayout,
            sidebar: $displayedSidebar,
            notice: $drawerNotice,
            onSelect: { selectConversation($0, feedback: $1) },
            onSelectSearch: { row in
                guard workspace.connectedSearchOrigin(for: row) else {
                    let message = row.hostName.map { "Reconnect \($0) to open this match." }
                        ?? "Reconnect to the original host to open this match."
                    drawerNotice = DrawerNotice(message: message)
                    AccessibilityNotification.Announcement(message).post()
                    return .unchanged
                }
                return selectConversation(row.openingAddress, opening: row.itemKey.map { ConversationSearchOpening(itemKey: $0, findTerm: row.findTerm) })
            },
            onAskSearch: {
                let query = window.search.query
                openNewChatWithKeyboard()?.askConversationSearch(query)
            },
            onOpenDraft: openUnsentDraft,
            onStartNew: startNewChat(onHostID:),
            onShowSettings: {
                dismissComposerFocus()
                closeHistoryDrawer()
                #if os(iOS)
                showSettings = true
                #else
                openSettings()
                #endif
            },
            onFork: forkConversation,
            onFocusComposer: { inputFocused = true }
        )
    }

    private func forkConversation(_ address: ConversationAddress) {
        guard !workspace.refusesSwitchWhileDictating else { return presentDictationRefusal() }
        dismissComposerFocus()
        closeHistoryDrawer()
        Task {
            await workspace.forkConversation(at: address)
        }
    }

    private func draftInsertion(_ text: String?) -> ChatWorkspaceModel.DraftInsertion? {
        guard let text, !text.isEmpty else { return nil }
        return .init(text: text) {
            guard !blocksComposerFocus else { return }
            inputFocused = true
        }
    }

    @discardableResult
    private func selectConversation(_ address: ConversationAddress, opening: ConversationSearchOpening? = nil,
                                    draft: String? = nil, feedback: HapticEvent? = .selection) -> ChatWorkspaceModel.ConversationSwitchOutcome {
        #if RC_PERF_HARNESS
        #if os(iOS)
        PerfHarness.shared.willSelectRow(address)
        #endif
        #endif
        let outcome = workspace.switchConversation(to: address, opening: opening, in: window, draft: draftInsertion(draft))
        #if RC_PERF_HARNESS
        #if os(iOS)
        if outcome != .changed { PerfHarness.shared.cancelRowSelection() }
        #endif
        #endif
        logger.notice(
            "history select view=\(viewID) address=\(address.id) outcome=\(String(describing: outcome)) presented=\(screen.executionTarget.id)|\(screen.activeSessionID ?? "none") \(workspace.windowDiagnostics(window))"
        )
        guard outcome != .refusedWhileDictating else {
            presentDictationRefusal()
            return outcome
        }
        #if os(iOS)
        dismissComposerFocus()
        #endif
        closeHistoryDrawer()
        if outcome == .changed, let feedback { HapticService.shared.play(feedback) }
        return outcome
    }

    private var usesPersistentSidebar: Bool {
        SidebarPresentation.isPersistent(sizeClass: horizontalSizeClass)
    }

    private var isHistorySettledOpen: Bool {
        usesPersistentSidebar ? drawerPresentation.isOpen : drawerPresentation.isSettledOpen
    }

    private var isHistoryCovering: Bool {
        isHistorySettledOpen && !usesPersistentSidebar
    }

    private var isChatSurfaceVisible: Bool {
        isWindowVisible && !isHistoryCovering && !isVoiceModePresented && !isCameraPresented && !isVisualViewerPresented && screen.gallery == nil
    }

    private func toggleHistory() {
        dismissComposerFocus()
        drawerPresentation.isOpen.toggle()
    }

    private func toggleInspector() {
        #if os(macOS)
        isInspectorPresented.toggle()
        #endif
    }

    private func reviewChanges() {
        #if os(macOS)
        if isInspectorPresented && isReviewingChanges && changeReview?.reply == nil {
            isInspectorPresented = false
            return
        }
        #endif
        guard let directory = screen.workingDirectory else { return }
        dismissComposerFocus()
        showChangeReview(of: directory)
    }

    private func showChangeReview(of directory: String, reply: ReplyReview? = nil) {
        let client = screen.target.gatewayClient
        if changeReview?.reviews(conversation: screen.activeSessionID, directory: directory, through: client) != true {
            changeReview?.stop()
            reviews.model = ChangeReviewModel(conversation: screen.activeSessionID, directory: directory, client: client,
                                            summary: screen.changeSummary)
        }
        if let reply { changeReview?.open(reply) } else { changeReview?.reopen() }
        isReviewingChanges = true
        #if os(macOS)
        isInspectorPresented = true
        #endif
    }

    private func followChangeReview() {
        guard let model = changeReview, !reviewsCurrentConversation(model) else { return }
        model.stop()
        if !model.hasDrafts {
            reviews.model = nil
            if model.reply == nil, isShowingChangeReview, let directory = screen.workingDirectory {
                showChangeReview(of: directory)
                return
            }
        }
        isReviewingChanges = false
    }

    private func reviewsCurrentConversation(_ model: ChangeReviewModel) -> Bool {
        model.reviews(conversation: screen.activeSessionID, directory: screen.workingDirectory, through: screen.target.gatewayClient)
    }

    private var isShowingChangeReview: Bool {
        #if os(macOS)
        isReviewingChanges && isInspectorPresented
        #else
        isReviewingChanges
        #endif
    }

    private func addReviewComments(_ comments: String) -> Bool {
        guard let changeReview, reviewsCurrentConversation(changeReview), screen.insertReviewComments(comments) else { return false }
        #if os(iOS)
        isReviewingChanges = false
        #endif
        inputFocused = true
        HapticService.shared.play(.commit)
        return true
    }

    private var isReviewingChangesSheet: Bool {
        #if os(iOS)
        isReviewingChanges
        #else
        false
        #endif
    }

    private func editAsFork(_ message: ChatMessage) {
        Task {
            guard let address = await screen.prepareEditAsFork(message) else { return }
            openUnsentDraft(address)
        }
    }

    private func openUnsentDraft(_ address: UnsentDraftAddress) {
        let outcome = workspace.openUnsentDraft(address, in: window)
        guard outcome != .refusedWhileDictating else { return presentDictationRefusal() }
        #if os(iOS)
        dismissComposerFocus()
        #endif
        closeHistoryDrawer()
        if outcome == .changed { HapticService.shared.play(.selection) }
    }

    private func startNewChat(onHostID hostID: UUID) {
        guard !workspace.refusesSwitchWhileDictating else { return presentDictationRefusal() }
        dismissComposerFocus()
        workspace.startNewConversation(onHostID: hostID, in: window)
        closeHistoryDrawer()
    }

    private func startNewChatInHome() {
        guard let destination = workspace.startNewConversation(onHostID: screen.hostID, in: window) else { return }
        Task { await destination.updateWorkingDirectoryToRemoteHome() }
    }

    private func closeHistoryDrawer() {
        guard !usesPersistentSidebar else { return }
        drawerPresentation.isOpen = false
    }

    private func presentDictationRefusal() {
        let notice = DrawerNotice(message: "Finish dictating before switching chats.")
        drawerNotice = notice
        HapticService.shared.play(.refused)
        AccessibilityNotification.Announcement(notice.message).post()
    }

    private func openDirectoryPickerFromHeader() {
        guard showDirectoryPicker == false else { return }
        dismissComposerFocus()
        showDirectoryPicker = true
    }
}

private struct DrawerOpenChange: ViewModifier {
    let presentation: DrawerPresentation
    let action: (Bool) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: presentation.isOpen, initial: true) { _, open in action(open) }
    }
}

private struct ConversationAgentsProbe: View {
    let screen: ChatScreenModel
    let isPaused: Bool

    private struct Key: Equatable {
        let agents: UUID?
        let children: Set<String>
        let tailReady: Bool
        let isPaused: Bool
    }

    var body: some View {
        let agents = screen.conversationAgents
        Color.clear
            .task(id: Key(agents: agents?.id, children: screen.currentConversationChildren,
                          tailReady: screen.loadingTranscriptID == nil && screen.historyEdges.status[.newer] != .failed, isPaused: isPaused)) {
                guard !isPaused, screen.loadingTranscriptID == nil, screen.historyEdges.status[.newer] != .failed, let agents else { return }
                agents.observeChildren(screen.currentConversationChildren)
                await agents.refreshIfNeeded()
            }
    }
}
