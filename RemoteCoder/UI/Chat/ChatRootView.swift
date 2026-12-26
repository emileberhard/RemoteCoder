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
    @State private var actions = ChatScreenActions()
    @State private var window: ChatWindowModel?
    @State private var composerSafeAreaOverlap: CGFloat = 0

    var body: some View {
        let failure = workspace.draftRetirementFailure(for: window?.selectedTarget)
        VStack(spacing: 0) {
            ZStack {
                if let window, let screen = window.selectedScreen {
                    ChatScreen(
                        workspace: workspace, window: window, screen: screen, openingEvent: $openingEvent, eventPresenter: eventPresenter,
                        actions: actions,
                        composerSafeAreaOverlap: workspace.accountMigrationIssue == nil && failure == nil ? composerSafeAreaOverlap : 0
                    )
                } else if let failure, failure.target == window?.selectedTarget {
                    draftFailureNotice(failure)
                } else if workspace.selectedHost != nil {
                    LateContent { ProgressView("Loading workspace…") }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background { ThemedAppBackground() }
                } else {
                    GatewayHostsSettings(settings: workspace.settings, workspace: workspace) { hosts in
                        NavigationStack {
                            Form { hosts }
                                .navigationTitle("Gateway configuration")
                        }
                    }
                }
            }
            if let issue = workspace.accountMigrationIssue {
                Text(issue).scaledFont(.footnote).foregroundStyle(.red).padding()
            }
            if let failure, window?.selectedScreen != nil || failure.target != window?.selectedTarget {
                draftFailureNotice(failure)
            }
        }
        .background { CompletionNotificationOverlay(workspace: workspace) }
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
    unowned let actions: ChatScreenActions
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
    @State private var columnFit = ChatColumnFit()
    @SceneStorage("chat.inspectorContent") private var inspectorContent: ConversationInspectorContent?
    #endif
    @State private var reviews = ReviewPresentation()
    #if os(iOS)
    @State private var isReviewingChanges = false
    #else
    private var inspectorRequested: Bool { inspectorContent != nil || screen.viewer.presented != nil }

    private func updateColumns(_ change: ChatColumnFit.Change) {
        columnFit.update(change, drawer: window.drawer, inspectorRequested: inspectorRequested)
    }

    private var isInspectorPresented: Bool {
        get { columnFit.showsInspector(requested: inspectorRequested, sidebarOpen: window.drawer.isOpen) }
        nonmutating set {
            if newValue {
                if !inspectorRequested { inspectorContent = .details }
            } else {
                inspectorContent = nil
                screen.closeVisual()
                reviews.model?.stop()
            }
            columnFit.update(.inspector, drawer: window.drawer, inspectorRequested: newValue)
        }
    }

    private var isReviewingChanges: Bool {
        guard isInspectorPresented, inspectorContent == .changeReview, screen.viewer.presented == nil, reviews.file == nil,
              let model = reviews.visibleReview(for: screen) else { return false }
        return model.turnID == latestReviewTurnID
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
    @Environment(AppThemeStore.self) private var themeStore

    // Drawer state
    @State private var viewID = String(UUID().uuidString.prefix(6))
    @State private var history = DrawerHistory()
    @State private var find = TranscriptFind()
    @State private var commandPalette: CommandPaletteCatalog?
    @State private var renamingChat: ChatRenameRequest?
    @State private var fileImportRequest = 0
    private let logger = AppLogger(category: "ChatScreen")

    var body: some View {
        eventPresenter?.install(for: screen, perform: perform)
        actions.bind(actionHandlers)
        let surface = ChatSidebarContainer(
            isPersistent: usesPersistentSidebar,
            presentation: window.drawer,
            setSidebarOpen: setSidebarOpen
        ) {
            mainChatSurface
        } sidebar: {
            historyDrawer
        }
        #if os(macOS)
        .defaultFocus($inputFocused, commandPalette == nil)
        #endif
        .modifier(conversationDetails)
        #if os(macOS)
        .frame(minWidth: 0, maxWidth: .infinity)
        .onGeometryChange(for: Bool.self, of: { ChatColumnFit.fits(width: $0.size.width) }) { updateColumns(.capacity($0)) }
        .onChange(of: screen.viewer.presented?.id) { _, visual in
            if visual != nil || !inspectorRequested { updateColumns(.inspector) }
        }
        #endif
        .overlay { HostEdgeGlow(target: screen.target) }
        .overlay {
            if let commandPalette {
                CommandPalette(catalog: commandPalette, cancel: dismissPalette, dismiss: { self.commandPalette = nil })
            }
        }
        .chatRenamePrompt($renamingChat, workspace: workspace)
        #if os(iOS)
        .reasoningPickerOverlay()
        #endif
        .directoryQuickSwitchOverlay(isEnabled: !showDirectoryPicker && !isShowingSettingsSheet && !isVoiceModePresented, cover: historyCover)
        .onChange(of: blocksChatNavigation) { _, blocked in
            if blocked { window.cancelComposerFocus() }
        }
        .background {
            HistoryCoverEffects(cover: historyCover, workspace: workspace, window: window,
                                isUncovered: isUncovered, chatVisibility: chatVisibility)
        }
        .onChange(of: screen.acceptsConversationInput) { _, acceptsInput in
            if !acceptsInput { composerPresentations.dismiss() }
        }
        .onChange(of: reviews.request?.id) { _, _ in
            guard let request = reviews.request else { return }
            reviews.request = nil
            guard screen.hostID == request.hostID, screen.activeSessionID == request.threadID else { return }
            showChangeReview(turnID: request.footprint.turnID, file: request.file.map {
                ReviewPresentation.OpenFile(footprint: request.footprint, file: $0)
            })
        }
        .modifier(ReviewedConversationChange(screen: screen, action: followChangeReview))
        #if os(macOS)
        .background {
            ChatWindowActionsPublisher(context: ChatWindowActionContext(
                workspace: workspace,
                window: window,
                screen: screen,
                find: find,
                history: history,
                isSidebarOpen: window.drawer.isOpen,
                isInspectorOpen: isInspectorPresented,
                isReviewingChanges: isReviewingChanges,
                isShowingAgents: isShowingAgents,
                newChat: { startNewChat(onHostID: screen.hostID) },
                newChatInHomeFolder: { startChat(.home) },
                newChatOnHost: startNewChat(onHostID:),
                selectFavorite: { startChat(.favorite($0)) },
                toggleSidebar: toggleHistory,
                toggleInspector: toggleInspector,
                reviewChanges: reviewChanges,
                focusComposer: { inputFocused = true },
                chooseFolder: openDirectoryPickerFromHeader,
                returnToParent: returnToAgentParent,
                selectConversation: selectFromCommand,
                fork: forkConversation,
                renameChat: { renamingChat = ChatRenameRequest(address: $0, title: screen.openConversationTitle) },
                regenerateName: { address in
                    workspace.regenerateTitle(at: address) { screen.present(.conversation("Could not regenerate name: \($0)")) }
                },
                toggleAgents: toggleAgents,
                attachFile: { fileImportRequest += 1 },
                toggleCommandPalette: togglePalette
            ))
        }
        #endif
        #if RC_PERF_HARNESS
        .background {
            PerformanceReplaySidebarPublisher(window: window, history: history, isPersistent: usesPersistentSidebar, isOpen: { window.drawer.isOpen },
                                              toggle: toggleHistory, select: { selectConversation($0) }, startNewChat: startNewChat(onHostID:))
        }
        #endif
        return surface
        #if os(iOS)
        .onChange(of: usesPersistentSidebar, initial: true) { _, persistent in window.drawer.isOpen = persistent }
        #endif
        .onAppear {
            VoiceModeDiagnostics.log("chat screen appeared")
            #if os(iOS)
            layoutRecorder?.drawerChanged(window.drawer.isOpen)
            #endif
        }
        .onChange(of: ObjectIdentifier(screen), initial: true) { _, _ in
            logger.notice("chat screen presents view=\(viewID) window=\(window.logID) target=\(screen.executionTarget.id) thread=\(screen.activeSessionID ?? "none")")
        }
        .background {
            ChatNavigationKeys(model: window) { key in
                guard !blocksChatNavigation, !(historyCover.showsHistory && window.search.isActive) else { return false }
                #if os(macOS)
                history.pauseForNavigation()
                let items = history.navigationItems(in: window, workspace: workspace)
                let current = window.navigationAddress
                #else
                let visible = historyCover.showsHistory ? history.snapshot : nil
                let items = (visible ?? workspace.sidebarSnapshot(arrangedBy: .live(at: .now), in: window)).items
                let current = screen.openAddress
                #endif
                if let address = key.destination(from: current, in: items) {
                    #if os(macOS)
                    if inputFocused { selectFromCommand(address) }
                    else { selectConversation(address) }
                    #else
                    selectConversation(address)
                    #endif
                }
                return true
            }
            .frame(width: 0, height: 0)
        }
        .modifier(WindowVisibility(isVisible: $isWindowVisible))
        .onChange(of: isWindowVisible, initial: true) { _, visible in
            workspace.setWindowVisible(window, isVisible: visible)
        }
        .onDisappear {
            window.cancelComposerFocus()
            eventPresenter?.remove(screen)
        }
        .task(id: scenePhase == .active ? openingEvent : nil) {
            guard scenePhase == .active, let event = openingEvent else { return }
            openingEvent = nil
            event.performIfCurrent(in: window, navigationGeneration: workspace.navigationGeneration, perform: perform)
        }
        .modifier(DrawerOpenChange(presentation: window.drawer, action: drawerOpenChanged))
        .background {
            ConversationAgentsProbe(screen: screen, isPaused: scenePhase != .active)
        }
        #if os(iOS)
        .sheet(isPresented: $showSettings) {
            SettingsView(workspace: workspace, onOpenConversation: closeHistoryDrawer)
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
                #if os(macOS)
                startChat(.home)
                #else
                openNewChatWithKeyboard()?.selectNewChatHome()
                #endif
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
        requestKeyboard(for: destination)
        return destination
    }

    private func askSearch() {
        let query = window.search.query
        let outcome = workspace.switchToNewConversation(onHostID: screen.hostID, in: window) { destination in
            requestKeyboard(for: destination)
            destination.askConversationSearch(query)
        }
        guard outcome != .refusedWhileDictating else { return presentDictationRefusal() }
        dismissNewChatOverlays()
    }

    private func requestKeyboard(for destination: ChatScreenModel) {
        // If we were in voice mode, give the cover a moment to dismiss before focusing.
        window.requestComposerFocus(for: destination) {
            guard !blocksComposerFocus else { return }
            inputFocused = true
        }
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
                    ChatComposerInset(
                        screen: screen, workspace: workspace, window: window, actions: actions, focus: $inputFocused,
                        presentations: composerPresentations, namespace: composerNS, fileImportRequest: fileImportRequest,
                        safeAreaOverlap: composerSafeAreaOverlap
                    )
                    .environment(\.surfaceVisibility, SurfaceVisibility(chatVisibility))
                    #if os(macOS)
                    .disabled(commandPalette != nil)
                    #endif
                }
                .composerAttachmentDrop(screen: screen)
                .modifier(chatChrome)
                .background { ThemedAppBackground() }
            .modifier(HostFilePresentation(opener: screen.target.fileOpener, isBlocked: blocksFilePresentation, cover: historyCover, scope: nil))
            .modifier(ChatScreenPresentations(
                workspace: workspace,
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
        .modifier(ConversationSwitchMotion(screen: screen))
        #if os(iOS)
        .environment(\.transcriptCrossfade, window.crossfade)
        #endif
        .onChange(of: screen.viewer.presented?.id) { _, visual in
            guard visual != nil else { return }
            dismissComposerFocus()
            if statusPanel == .visuals {
                withTransaction(\.disablesAnimations, true) { statusPanel = nil }
            }
        }
        #if os(iOS)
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
                                   actions: actions, statusPanel: $statusPanel,
                                   agentsPresented: Binding(get: { isShowingAgents }, set: { if $0 != isShowingAgents { toggleAgents() } }))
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
        ConversationDetailsPresentation(screen: screen, workspace: workspace, window: window, onOpenAgent: { actions.selectConversation($0) },
            isPresented: Binding(get: { isInspectorPresented }, set: { if $0 != isInspectorPresented { isInspectorPresented = $0 } }),
            selection: Binding(get: { inspectorContent ?? .details }, set: { mode in
                if mode == .changeReview, screen.canReviewChanges, reviews.visibleReview(for: screen) == nil {
                    reviewChanges()
                } else {
                    inspectorContent = mode
                }
            }), reviews: reviews, reviewChanges: reviewChanges, onAddReviewComments: addReviewComments)
        #else
        ConversationDetailsPresentation(screen: screen, reviews: reviews,
            isReviewingChanges: $isReviewingChanges, onAddReviewComments: addReviewComments)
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
        screen.gallery != nil || showDirectoryPicker || isShowingSettingsSheet || isVoiceModePresented || isCameraPresented || presentedQuestion != nil
            || screen.target.fileImports.errorMessage != nil || screen.alert?.message != nil
    }

    private var blocksComposerFocus: Bool {
        historyCover.hidesChat || blocksChatNavigation
    }

    private var blocksChatNavigation: Bool {
        blocksFilePresentation || renamingChat != nil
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

    private var isShowingAgents: Bool {
        #if os(macOS)
        isInspectorPresented && inspectorContent == .agents && screen.viewer.presented == nil
        #else
        statusPanel == .agents
        #endif
    }

    private func toggleAgents() {
        #if os(macOS)
        if isShowingAgents {
            isInspectorPresented = false
        } else {
            statusPanel = nil
            screen.closeVisual()
            inspectorContent = .agents
            isInspectorPresented = true
        }
        #else
        statusPanel = isShowingAgents ? nil : .agents
        #endif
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
            #if os(iOS)
            dismissComposerFocus()
            #endif
            window.collapseDrawerReveals()
        }
    }

    private func selectFromCommand(_ address: ConversationAddress) {
        guard selectConversation(address) != .refusedWhileDictating else { return }
        window.focusAfterOpening(.conversation(address), perform: actions.focusComposer)
    }

    private func togglePalette(_ actions: ChatWindowActions) {
        guard commandPalette == nil else { return dismissPalette() }
        let catalog = CommandPaletteCatalog(actions: actions, restoresComposerFocus: inputFocused)
        dismissComposerFocus()
        commandPalette = catalog
    }

    private func dismissPalette() {
        let restore = commandPalette?.restoresComposerFocus == true
        commandPalette = nil
        if restore { requestKeyboard(for: screen) }
    }

    private func dismissComposerFocus() {
        window.cancelComposerFocus()
        inputFocused = false
    }

    private var historyDrawer: some View {
        ConversationHistoryView(
            workspace: workspace,
            window: window,
            cover: historyCover,
            isUncovered: isWindowVisible && !isVoiceModePresented,
            history: history,
            screenActions: actions
        )
    }

    private var actionHandlers: ChatScreenActions.Handlers {
        ChatScreenActions.Handlers(
            dismissComposerFocus: dismissComposerFocus,
            focusComposer: { inputFocused = true },
            selectConversation: { selectConversation($0, feedback: $1) },
            selectSearchResult: selectSearchResult,
            askSearch: askSearch,
            openDraft: openUnsentDraft,
            startNewChat: startNewChat(onHostID:),
            showSettings: openSettingsFromDrawer,
            forkConversation: forkConversation,
            editAsFork: editAsFork,
            reviewChanges: reviewChanges,
            openVoiceMode: {
                #if os(iOS)
                openVoiceChat(startsFreshChat: false)
                #endif
            },
            revealQuestion: reveal(question:),
            askAgentParent: askAgentParent(at:)
        )
    }

    private func selectSearchResult(_ row: ConversationSearchRow) -> ChatWorkspaceModel.ConversationSwitchOutcome {
        guard workspace.connectedSearchOrigin(for: row) else {
            let message = row.hostName.map { "Reconnect \($0) to open this match." }
                ?? "Reconnect to the original host to open this match."
            history.notice = DrawerNotice(message: message)
            AccessibilityNotification.Announcement(message).post()
            return .unchanged
        }
        return selectConversation(row.openingAddress, opening: row.itemKey.map { ConversationSearchOpening(itemKey: $0, findTerm: row.findTerm) })
    }

    private func openSettingsFromDrawer() {
        dismissComposerFocus()
        #if os(iOS)
        showSettings = true
        #else
        closeHistoryDrawer()
        openSettings()
        #endif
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

    private var historyCover: HistoryCover {
        HistoryCover(drawer: window.drawer, isPersistent: usesPersistentSidebar)
    }

    private var isUncovered: Bool {
        isWindowVisible && !isVoiceModePresented && !isCameraPresented && !isVisualViewerPresented && screen.gallery == nil
    }

    private func setSidebarOpen(_ open: Bool) {
        guard open != window.drawer.isOpen else { return }
        #if os(macOS)
        updateColumns(.sidebar(open))
        #else
        window.drawer.isOpen = open
        #endif
    }

    private func toggleHistory() {
        guard !usesPersistentSidebar else {
            #if os(iOS)
            dismissComposerFocus()
            #endif
            setSidebarOpen(!window.drawer.isOpen)
            return
        }
        window.drawer.move(open: !window.drawer.isOpen)
    }

    #if os(macOS)
    private func toggleInspector() {
        isInspectorPresented.toggle()
    }
    #endif

    private var latestReviewTurnID: String? {
        screen.changes.isVisible ? screen.changes.edits?.turnId : nil
    }

    private func reviewChanges() {
        #if os(macOS)
        if isReviewingChanges {
            toggleInspector()
            return
        }
        #endif
        showChangeReview(turnID: latestReviewTurnID, file: nil)
    }

    private func showChangeReview(turnID: String?, file: ReviewPresentation.OpenFile?) {
        guard reviews.open(on: screen, turnID: turnID, file: file) else { return }
        dismissComposerFocus()
        #if os(macOS)
        screen.closeVisual()
        inspectorContent = .changeReview
        isInspectorPresented = true
        #else
        isReviewingChanges = true
        #endif
    }

    private func followChangeReview() {
        reviews.follow(screen)
        #if os(iOS)
        if reviews.model == nil { isReviewingChanges = false }
        #endif
    }

    private func addReviewComments(_ comments: String) -> Bool {
        guard reviews.visibleReview(for: screen) != nil, screen.insertReviewComments(comments) else { return false }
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

    private var chatChrome: ChatScreenChrome {
        #if os(macOS)
        ChatScreenChrome(workspace: workspace, screen: screen, onReturnToParent: returnToAgentParent,
                         onChooseFolder: openDirectoryPickerFromHeader, newChat: startChat,
                         isInspectorOpen: isInspectorPresented, toggleInspector: toggleInspector,
                         isReviewingChanges: isReviewingChanges, reviewChanges: reviewChanges)
        #else
        ChatScreenChrome(workspace: workspace, screen: screen, onReturnToParent: returnToAgentParent,
                         onOpenConversations: usesPersistentSidebar ? nil : { window.drawer.move(open: true) },
                         onChooseFolder: openDirectoryPickerFromHeader,
                         onNewChat: { workspace.startNewConversation(on: screen, in: window) },
                         onNewChatInHome: startNewChatInHome)
        #endif
    }

    #if os(macOS)
    private func startChat(_ location: ChatScreenChrome.Destination) {
        let hostID: UUID
        switch location {
        case .home: hostID = screen.hostID
        case .host(let id): hostID = id
        case .favorite(let folder):
            if folder.hostID == screen.hostID, screen.shownNewChatDraft != nil {
                workspace.selectFavorite(folder, from: screen, ifStillShowing: screen.currentConversationID)
                requestKeyboard(for: screen)
                return
            }
            hostID = folder.hostID
        }
        let outcome = workspace.switchToNewConversation(onHostID: hostID, in: window) { destination in
            switch location {
            case .host: break
            case .home: destination.selectNewChatHome()
            case .favorite(let folder): destination.selectWorkingDirectory(folder.path)
            }
            requestKeyboard(for: destination)
        }
        guard outcome != .refusedWhileDictating else { return presentDictationRefusal() }
        dismissNewChatOverlays()
    }
    #else
    private func startNewChatInHome() {
        workspace.startNewConversation(onHostID: screen.hostID, in: window)?.selectNewChatHome()
    }
    #endif

    private func startNewChat(onHostID hostID: UUID) {
        #if os(macOS)
        startChat(.host(hostID))
        #else
        guard workspace.switchToNewConversation(onHostID: hostID, in: window) != .refusedWhileDictating else {
            return presentDictationRefusal()
        }
        dismissComposerFocus()
        closeHistoryDrawer()
        #endif
    }

    private func closeHistoryDrawer() {
        guard !usesPersistentSidebar else { return }
        window.drawer.move(open: false)
    }

    private func presentDictationRefusal() {
        let notice = DrawerNotice(message: "Finish dictating before switching chats.")
        if window.drawer.isOpen {
            history.notice = notice
        } else {
            screen.present(.conversation(notice.message))
        }
        HapticService.shared.play(.refused)
        AccessibilityNotification.Announcement(notice.message).post()
    }

    private func openDirectoryPickerFromHeader() {
        guard showDirectoryPicker == false else { return }
        dismissComposerFocus()
        showDirectoryPicker = true
    }
}

private struct HistoryCoverEffects: View {
    private struct HistoryState: Equatable {
        let isOpen: Bool
        let overlaysTranscript: Bool
    }

    let cover: HistoryCover
    let workspace: ChatWorkspaceModel
    let window: ChatWindowModel
    let isUncovered: Bool
    let chatVisibility: SurfaceVisibilityState

    var body: some View {
        let state = HistoryState(isOpen: cover.showsHistory, overlaysTranscript: !cover.isPersistent)
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: cover.hidesChat) { _, hidden in
                if hidden { window.cancelComposerFocus() }
            }
            .onChange(of: isUncovered && !cover.hidesChat, initial: true) { _, visible in chatVisibility.isVisible = visible }
            .task(id: state) {
                workspace.setHistoryDrawerOpen(state.isOpen, overlaysTranscript: state.overlaysTranscript, in: window)
            }
    }
}

private struct DrawerOpenChange: ViewModifier {
    let presentation: DrawerPresentation
    let action: (Bool) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: presentation.isOpen, initial: true) { _, open in action(open) }
    }
}

private struct ReviewedConversationChange: ViewModifier {
    let screen: ChatScreenModel
    let action: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: screen.activeSessionID) { action() }
            .onChange(of: ObjectIdentifier(screen.target.gatewayClient)) { action() }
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

private struct ConversationSwitchMotion: ViewModifier {
    private struct Visit: Equatable {
        let conversation: ObjectIdentifier
        let isLoading: Bool
    }

    let screen: ChatScreenModel

    func body(content: Content) -> some View {
        let visit = Visit(conversation: ObjectIdentifier(screen.transcriptReadingPosition), isLoading: screen.loadingTranscriptID != nil)
        content
            .transaction(value: visit) { $0.disablesAnimations = true }
            .transaction { if visit.isLoading { $0.disablesAnimations = true } }
    }
}
