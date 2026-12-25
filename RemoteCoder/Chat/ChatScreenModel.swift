import Foundation
import Observation
import OSLog
import PhotosUI
import SwiftUI

enum HeldDictationOutcome {
    case readyToSend, unsent
}

@MainActor
@Observable
final class ChatScreenModel: HistoryEdgeHost, RealtimeVoicePreparationHost {
    private enum OwnedTask: Hashable {
        case snapshots, resume, settingsUpdate, compaction, compactionStatus, draftLoad, sharedItems(UUID)
        case searchAsk
    }

    @ObservationIgnored let voiceRecordings = VoiceMessageRecording.Cache()
    private(set) var currentDraft: ComposerDraft?
    private(set) var currentConversationID = UUID()
    // Drives the transcript view's identity. Changes only on explicit
    // conversation switches (resume/fork/new chat), never when a draft chat
    // gains a session id mid-turn, so the scroll view is never recreated
    // while the user is watching it.
    private(set) var transcriptIdentity: String = UUID().uuidString {
        didSet {
            if oldValue != transcriptIdentity {
                gallery = nil
                fileOpener.invalidate()
            }
        }
    }
    private(set) var transcriptReadingPosition = TranscriptReadingPosition()
    private(set) var transcriptRowPresentations = TranscriptRowPresentations()
    @ObservationIgnored let transcriptSurfaceID = UUID()
    private(set) var presentation = TargetPresentation()
    private(set) var activeSessionID: String?
    private(set) var activeModelProvider: ThreadModelProvider?
    var activeConversation: ConversationHeader?
    private(set) var loadingTranscriptID: String?
    private(set) var alert: ScreenAlert?
    private(set) var conversationAgents: ConversationAgentsModel?
    private(set) var changeSummary: ChangeSummaryModel?
    private(set) var contextWindowUsage: ContextWindowUsage?
    private(set) var compaction: ConversationCompaction?
    @ObservationIgnored private var preparingRenderWindows: [UUID: [ChatMessage]] = [:]
    @ObservationIgnored private(set) var messages: [ChatMessage] = [] {
        didSet { renderedMessages.evictIfNeeded() }
    }

    var renderWindowIDs: [UUID] { messages.map(\.id) + preparingRenderWindows.values.joined().map(\.id) }
    private var projectedForkBoundaries: [UUID: ForkBoundary] = [:]
    var forkBoundaries: [UUID: ForkBoundary] {
        guard let activeSessionID else { return projectedForkBoundaries.filter { $0.value.isTurnEnd } }
        guard target.forksAtTurnBoundaries(threadID: activeSessionID), target.supports(.fork, threadID: activeSessionID) else {
            return [:]
        }
        guard target.supportsItemForks(threadID: activeSessionID) else {
            return projectedForkBoundaries.filter { $0.value.isTurnEnd }
        }
        return projectedForkBoundaries
    }
    private var projectedEditBases: [UUID: MessageEditBase] = [:]
    var editBases: [UUID: MessageEditBase] {
        guard let activeSessionID else { return projectedEditBases }
        guard target.forksAtTurnBoundaries(threadID: activeSessionID) else { return [:] }
        guard !target.supports(.fork, threadID: activeSessionID) else { return projectedEditBases }
        return projectedEditBases.filter { $0.value == .threadStart }
    }
    var isComposerFocused = false
    private(set) var composerSends = 0
    @ObservationIgnored private var currentStream = TranscriptStream.empty
    private(set) var stream: TranscriptStream {
        get {
            access(keyPath: \.stream)
            return currentStream
        }
        set {
            if newValue == currentStream {
                currentStream = newValue
            } else if currentStream.items.isEmpty || newValue.items.isEmpty {
                withMutation(keyPath: \.stream) { currentStream = newValue }
            } else {
                var arrival = Transaction()
                arrival.disablesAnimations = loadingTranscriptID != nil || !newValue.continues(currentStream)
                withTransaction(arrival) {
                    withMutation(keyPath: \.stream) { currentStream = newValue }
                }
            }
        }
    }
    var streamItems: [ChatStreamItem] { stream.items }

    var presentedStream: TranscriptStream {
        let stream = self.stream
        #if os(iOS)
        if stream.items.endsAtNewerHistoryEdge,
           (loadingTranscriptID != nil && searchResumeID == nil) || historyEdges.isSeekingLatest { return .empty }
        #endif
        return stream
    }

    var isLoadingPresentedTranscript: Bool {
        (loadingTranscriptID != nil || historyEdges.isSeekingLatest) && presentedStream.items.isEmpty
    }

    private(set) var canPrefetchOlderHistory = false
    /// The earliest unanswered model question in the visible conversation.
    private(set) var pendingQuestion: QuestionPrompt?
    private(set) var questionPrompts: [String: QuestionPrompt] = [:]
    private(set) var pendingTranscriptRequest: TranscriptRowRequest?
    private(set) var searchFindRequest: TranscriptSearchFindRequest?
    @ObservationIgnored private(set) var selectedConversation: ConversationSession?
    @ObservationIgnored private var presentedRevision: UInt64 = 0
    @ObservationIgnored private var presentedCompletionAt: Int64?
    @ObservationIgnored private var markedCompletion: SeenCompletion?
    @ObservationIgnored private(set) var resumeLoadID: UUID?
    @ObservationIgnored private var searchResumeID: UUID?
    @ObservationIgnored private var showsRecentPresentation = false
    @ObservationIgnored private(set) var draftDestination: ComposerDraftStore.Destination
    private(set) var newChatDraftID: UUID
    @ObservationIgnored private var setupChoices: UInt64 = 0
    @ObservationIgnored var idleQuestionSubmissionBlock: (@MainActor () -> String?)?

    @ObservationIgnored let dictation: DictationSession
    @ObservationIgnored lazy var historyEdges = HistoryEdgeReader(
        host: self, historyService: historyService, conversations: conversations, networkPolicy: HistoryNetworkPolicy())
    @ObservationIgnored var historyOpenSignpost = HistoryOpenSignpost()

    @ObservationIgnored private let ownedTasks = OwnedTasks<OwnedTask>()
    @ObservationIgnored private let headerNavigation = ConversationHeaderNavigation()
    @ObservationIgnored private lazy var voicePreparation = RealtimeVoicePreparation(
        host: self, gateway: target.gatewayClient, conversations: conversations, history: historyService,
        voiceHistory: target.voiceHistoryStore, drafts: drafts)
    @ObservationIgnored let target: ChatTargetModel
    @ObservationIgnored let drafts: ComposerDraftStore
    @ObservationIgnored private let conversations: ConversationSessions
    @ObservationIgnored private let renderedMessages: RenderedMessageStore
    @ObservationIgnored let htmlVisualPreparation: HTMLVisualPreparation
    let viewer = VisualViewerModel()
    var gallery: PhotoGallery? {
        didSet { if oldValue?.id != gallery?.id { viewerCoverChanged() } }
    }
    @ObservationIgnored let touches = VisualTouches()
    private(set) var visuals = VisualCatalog.empty

    @ObservationIgnored private let fileOpener: HostFileOpener
    @ObservationIgnored private let historyService: GatewayHistoryService
    @ObservationIgnored private let logger = AppLogger(category: "ChatScreen")
    private static let streamingMotionLogger = Logger(subsystem: "emileberhard.RemoteCoder", category: "streaming-motion")

    init(target: ChatTargetModel, newChat: UUID) {
        self.target = target
        newChatDraftID = newChat
        draftDestination = .newChat(newChat)
        drafts = target.drafts
        conversations = target.conversations
        renderedMessages = target.renderedMessages
        htmlVisualPreparation = HTMLVisualPreparation(renderer: target.hostServices.htmlVisualRenderer)
        fileOpener = target.fileOpener
        historyService = target.historyService
        dictation = DictationSession(host: target, drafts: target.drafts)
        workingDirectory = HostPreferences.workingDirectory(hostID: target.hostID, defaults: target.chatDefaults)
        let model = target.newChatDefaultModel().model
        let reasoning = NewChatDefaults.reasoningSelection(defaults: target.chatDefaults)
        pickerSelection = ConversationSettingsSelection(
            model: model, reasoning: model.map { target.modelPickerPreferences.clamped(reasoning, for: $0) } ?? reasoning,
            fastMode: .selection(NewChatDefaults.speed(defaults: target.chatDefaults)))
        currentDraft = drafts.cachedDraft(for: draftDestination)
        if let draft = currentDraft {
            currentConversationID = draft.id
            adoptSetup(of: draft)
        } else {
            selectDraft(draftDestination)
        }
        htmlVisualPreparation.onBackgroundPreparationReady = { [weak target] in target?.warmConversationsIfIdle() }
        dictation.currentDraft = { [weak self] in
            guard let self, self.target.acceptsWork else { return nil }
            return self.currentDraft
        }
    }

    func showPreview(_ previewMessages: [ChatMessage]) {
        messages = previewMessages
        stream = TranscriptStream(previewMessages.map(ChatStreamItem.message))
    }

    #if DEBUG
    func showVisualPreview(_ catalog: VisualCatalog, threadID: String) {
        visuals = catalog
        activeSessionID = threadID
    }
    #endif

    func present(_ alert: ScreenAlert) {
        self.alert = alert
    }

    func dismissAlert() {
        alert = nil
    }

    // MARK: - Draft

    func selectDraft(_ destination: ComposerDraftStore.Destination) {
        drafts.requestFlush()
        ownedTasks.cancel(.draftLoad)
        draftDestination = destination
        currentDraft = drafts.cachedDraft(for: destination)
        guard currentDraft == nil else { return }
        ownedTasks.start(.draftLoad) { [weak self] in
            _ = await self?.prepareDraft(destination)
        }
    }

    func prepareDraft() async -> Bool {
        await prepareDraft(draftDestination)
    }

    private func prepareDraft(_ destination: ComposerDraftStore.Destination) async -> Bool {
        let choices = setupChoices
        let draft = await drafts.draft(for: destination)
        guard target.acceptsWork, !Task.isCancelled, draftDestination == destination else { return false }
        currentDraft = draft
        if let draft, ComposerDraftStore.Destination.isNewChat(key: destination.key) {
            currentConversationID = draft.id
            if setupChoices == choices { adoptSetup(of: draft) } else { recordNewChatSetup() }
        }
        resumeStagedUploads()
        return draft != nil
    }

    var draftErrorMessage: String? {
        drafts.errorMessage ?? drafts.destinationError(for: draftDestination)
    }

    func retryDraft() {
        if currentDraft == nil { selectDraft(draftDestination) }
        else { drafts.requestFlush() }
    }

    // MARK: - Presented conversation

    func revealTranscriptRow(_ rowID: String, highlighted: Bool = false) {
        requestTranscriptRow(rowID, anchor: .center, motion: .instant, highlighted: highlighted)
    }

    func consumeSearchFindRequest(_ id: UUID) {
        if searchFindRequest?.id == id { searchFindRequest = nil }
    }

    func requestTranscriptRow(_ rowID: String, anchor: UnitPoint, motion: TranscriptRowRequest.Motion, highlighted: Bool = false) {
        pendingTranscriptRequest = TranscriptRowRequest(rowID: rowID, anchor: anchor, motion: motion, highlighted: highlighted)
    }

    /// Internal so busy-state tests can place the conversation the user has open.
    func setActiveSessionID(_ sessionID: String?) {
        let trimmed = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String?
        if let trimmed, trimmed.isEmpty == false {
            normalized = trimmed
        } else {
            normalized = nil
        }

        if normalized != activeSessionID {
            #if os(macOS)
            transcriptReadingPosition.capture(scope: transcriptSurfaceID)
            #endif
            rememberConversationSettings()
            conversationAgents = normalized.flatMap(target.agents(threadID:))
            presentedCompletionAt = nil
            contextWindowUsage = nil
            activeModelProvider = nil
        }
        activeSessionID = normalized
        followChangeSummary()
        target.activeSessionChanged(to: normalized)
    }

    func refreshChangeSummary() {
        guard isOnScreen else { return }
        changeSummary?.refresh()
    }

    func followChangeSummary() {
        let reviewable = activeSessionID.flatMap { target.supports(.changes, threadID: $0) ? $0 : nil }
        guard changeSummary?.summarizes(conversation: reviewable, directory: workingDirectory) != true else { return }
        changeSummary?.stop()
        changeSummary = reviewable.flatMap { conversation in
            workingDirectory.map {
                ChangeSummaryModel(conversation: conversation, directory: $0, client: target.gatewayClient,
                                   views: changesViews(of: conversation),
                                   lastRead: target.recentConversations.changes(threadID: conversation),
                                   remember: { [weak target] in target?.recentConversations.record($0, threadID: conversation) })
            }
        }
    }

    private func changesViews(of conversation: String) -> ConversationChangesViews {
        ConversationChangesViews(
            read: { [weak target] in target?.conversationList.changesView(of: conversation) },
            activeTurnID: { [weak target] in target?.trackedTurnID(forThread: conversation) },
            write: { [weak target] view in target?.conversationList.setChangesView(view, threadID: conversation) },
            startPoints: { [weak self] in
                guard let self, activeSessionID == conversation else { return .none }
                return ChangesStartPoints(messages: messages)
            }
        )
    }

    func countChanges(from message: ChatMessage) {
        guard case .turnEnd(let turnID) = forkBoundaries[message.id] else { return }
        changeSummary?.select(.since(ChangesAnchor(turnID: turnID, boundary: .end)))
    }

    func adoptModelProvider(_ modelProvider: String?, threadID: String) {
        guard threadID == activeSessionID, target.switchDirectory.switchedHeader(for: threadID) == nil,
              let provider = ThreadModelProvider(modelProvider, provider: target.switchDirectory.nextProvider(threadID: threadID)),
              provider != activeModelProvider else { return }
        activeModelProvider = provider
    }

    func adoptAdmission(_ settings: TurnDispatcher.Settings, threadID: String) {
        guard activeSessionID == threadID else { return }
        let changedRoute = selectedModel?.provider != settings.model.provider ||
            selectedModel?.modelProvider?.id != settings.model.modelProvider?.id
        guard changedRoute || selectionIsCurrent(revision: settings.selectionRevision, threadID: threadID) else { return }
        pickerSelection.adopt(model: settings.model, reasoning: settings.reasoning, fastMode: settings.speedState)
    }

    func adoptReportedModel(_ modelID: String?, threadID: String, selectionRevision: UInt64) {
        guard activeModelProvider?.externalID != nil, let modelID, modelID != selectedModel?.id,
              selectionIsCurrent(revision: selectionRevision, threadID: threadID),
              let option = modelOption(id: modelID, threadID: threadID, effort: reasoningSelection.effort?.rawValue,
                                       reportedSpeed: speedState.selection) else { return }
        pickerSelection.adoptModel(option)
        refreshReasoningVisibility()
    }

    private func modelOption(id: String, threadID: String, effort: String?, reportedSpeed: ConversationSpeed?) -> ModelOption? {
        target.modelCatalog.option(id: id, provider: target.switchDirectory.nextProvider(threadID: threadID),
                                   modelProvider: threadID == activeSessionID ? activeModelProvider : nil,
                                   effort: effort, reportedSpeed: reportedSpeed)
    }

    func beginNewChat() {
        messages.removeAll()
        activeConversation = nil
        setActiveSessionID(nil)
        htmlVisualPreparation.cancelDemand()
        currentConversationID = currentDraft?.id ?? UUID()
        transcriptReadingPosition = TranscriptReadingPosition()
        transcriptRowPresentations = TranscriptRowPresentations()
        transcriptIdentity = UUID().uuidString
    }

    func showTranscript(identity: String, threadID: String) {
        transcriptIdentity = identity
        resetRendering()
        let retained = target.recentPresentation(threadID: threadID)?.session
        #if os(macOS)
        transcriptReadingPosition = retained?.readingPosition ?? TranscriptReadingPosition()
        #else
        transcriptReadingPosition = TranscriptReadingPosition()
        #endif
        transcriptRowPresentations = retained?.rowPresentations ?? TranscriptRowPresentations()
        showRecentPresentation(threadID: threadID)
    }

    func adopt(_ session: ConversationSession) async {
        currentConversationID = session.conversationID
        observe(session)
        presentedRevision = 0
        await publish(await session.snapshot())
    }

    func resetRendering() {
        ownedTasks.cancel(.searchAsk)
        searchFindRequest = nil
        htmlVisualPreparation.cancelDemand()
        closeVisual()
        visuals = .empty
        compaction = nil
        pendingTranscriptRequest = nil
        messages = []
        projectedForkBoundaries = [:]
        projectedEditBases = [:]
        stream = .empty
        canPrefetchOlderHistory = false
        pendingQuestion = nil
        questionPrompts = [:]
        selectedConversation = nil
        presentedCompletionAt = nil
        target.presentationChanged()
        ownedTasks.cancel(.snapshots)
        presentedRevision = 0
        showsRecentPresentation = false
    }

    func showablePresentation(threadID: String) -> RecentConversationCache.Presentation? {
        guard let presentation = target.recentPresentation(threadID: threadID) else { return nil }
        #if os(iOS)
        guard !presentation.stream.items.endsAtNewerHistoryEdge else { return nil }
        #endif
        return renderedMessages.hasOpeningRendered(presentation.messages) ? presentation : nil
    }

    private func showRecentPresentation(threadID: String) {
        guard let presentation = showablePresentation(threadID: threadID) else { return }
        messages = presentation.messages
        projectedForkBoundaries = presentation.forkBoundaries
        projectedEditBases = presentation.editBases
        stream = presentation.stream
        visuals = presentation.visuals
        renderedMessages.ensureRendered(presentation.messages)
        showsRecentPresentation = true
    }

    func observe(_ conversation: ConversationSession) {
        guard target.acceptsWork else { return }
        guard selectedConversation !== conversation || !ownedTasks.isRunning(.snapshots) else {
            target.presentationChanged()
            return
        }
        if activeSessionID == nil {
            conversation.rowPresentations.adopt(transcriptRowPresentations, readingPosition: conversation.readingPosition)
            #if os(macOS)
            conversation.readingPosition.record(isFollowingLatest: transcriptReadingPosition.isFollowingLatest,
                anchor: transcriptReadingPosition.anchor)
            #endif
        }
        #if os(macOS)
        transcriptReadingPosition = conversation.readingPosition
        #endif
        transcriptRowPresentations = conversation.rowPresentations
        selectedConversation = conversation
        target.questionScopesChanged()
        target.presentationChanged()
        ownedTasks.start(.snapshots) { [weak self] in
            let snapshots = await conversation.snapshots()
            var isInitialSnapshot = true
            for await snapshot in snapshots {
                guard !Task.isCancelled, let self else { return }
                if isInitialSnapshot {
                    self.target.questions.sessionBound(snapshot)
                    isInitialSnapshot = false
                }
                await self.publish(snapshot)
            }
        }
    }

    func publish(_ snapshot: ConversationSnapshot) async {
        guard admits(snapshot), let session = selectedConversation else { return }
        if snapshot.items.isEmpty, showsRecentPresentation {
            compaction = snapshot.compaction
            return
        }
        let preparationID = UUID()
        preparingRenderWindows[preparationID] = snapshot.messages
        defer {
            preparingRenderWindows.removeValue(forKey: preparationID)
            renderedMessages.evictIfNeeded()
        }
        if streamItems.isEmpty || showsRecentPresentation {
            await renderedMessages.prepareOpening(snapshot.messages)
        } else {
            await renderedMessages.prepareTail(snapshot.messages)
        }
        guard admits(snapshot) else { return }
        let span = PerfBuild.span("snapshot.apply")
        defer { span.end() }
        presentedRevision = snapshot.revision
        compaction = snapshot.compaction
        PerfBuild.count("publish")
        if snapshot.messages.contains(where: \.isStreaming) {
            Self.streamingMotionLogger.debug("publish revision=\(snapshot.revision)")
        }
        showsRecentPresentation = false
        messages = snapshot.messages
        projectedForkBoundaries = snapshot.forkBoundaries
        projectedEditBases = snapshot.editBases
        stream = snapshot.stream
        if visuals != snapshot.visuals {
            visuals = snapshot.visuals
            if viewer.resolve(in: visuals) == nil { closeVisual() }
        }
        canPrefetchOlderHistory = snapshot.canPrefetchOlder
        renderedMessages.ensureRendered(snapshot.messages)
        presentedCompletionAt = snapshot.lastTurnCompletedAt
        publishSeenCompletion()
        pendingQuestion = snapshot.pendingQuestion
        questionPrompts = snapshot.questionPrompts
        target.recordPresented(snapshot, session: session)
    }

    private func admits(_ snapshot: ConversationSnapshot) -> Bool {
        guard target.acceptsWork else { return false }
        return snapshot.conversationID == currentConversationID && snapshot.ownerID == selectedConversation?.identity
            && snapshot.threadID == activeSessionID && snapshot.revision >= presentedRevision
    }

    var isOnScreen: Bool { presentation.presented && target.isSceneLive }

    private var coversTranscript: Bool {
        if gallery != nil { return true }
        #if os(iOS)
        if viewer.presented != nil { return true }
        #endif
        return presentation.coversTranscript
    }

    func setPresentation(_ next: TargetPresentation) {
        guard target.acceptsWork, presentation != next else { return }
        let previous = presentation
        presentation = next
        if next.presented != previous.presented {
            renderedMessages.evictIfNeeded()
            if next.presented { renderedMessages.ensureRendered(messages) }
            presentedChanged(next.presented)
        }
        if next.drawerOpen != previous.drawerOpen { publishSeenCompletion() }
        historyEdges.setTranscriptCovered(coversTranscript)
        target.screenPresentationChanged()
    }

    private func presentedChanged(_ presented: Bool) {
        if presented {
            dictation.refreshRecoverable()
        } else {
            cancelPendingConversationOpen()
            gallery = nil
            closeVisual()
            ownedTasks.cancel(.searchAsk)
            historyOpenSignpost.abandon(.cancelled)
            dictation.finishForHandOff()
        }
    }

    private func viewerCoverChanged() {
        historyEdges.setTranscriptCovered(coversTranscript)
        publishSeenCompletion()
    }

    func publishSeenCompletion() {
        guard isOnScreen, !coversTranscript, let threadID = activeSessionID, let presentedCompletionAt else { return }
        let completion = SeenCompletion(threadID: threadID, completedAt: presentedCompletionAt)
        guard completion != markedCompletion else { return }
        markedCompletion = completion
        target.markCompletionSeen(threadID: threadID, completedAt: presentedCompletionAt)
    }

    // MARK: - Resume

    func recordTokenUsage(_ usage: CodexAppServerV2.ThreadTokenUsage?, threadID: String) {
        guard threadID == activeSessionID else { return }
        contextWindowUsage = usage.flatMap { ContextWindowUsage($0) }
    }

    func beginResumeLoad(threadID: String) -> UUID {
        contextWindowUsage = nil
        let loadID = UUID()
        resumeLoadID = loadID
        loadingTranscriptID = threadID
        return loadID
    }

    private func startResumeLoad(_ operation: @escaping @MainActor () async -> ResumeOutcome) {
        ownedTasks.start(.resume) { _ = await operation() }
    }

    func isCurrentResumeLoad(_ loadID: UUID, threadID: String) -> Bool {
        !Task.isCancelled && target.acceptsWork && resumeLoadID == loadID && activeSessionID == threadID
    }

    func finishResumeLoad() {
        loadingTranscriptID = nil
        resumeLoadID = nil
        searchResumeID = nil
    }

    func cancelResumeLoad() {
        ownedTasks.cancel(.resume)
        finishResumeLoad()
    }

    // MARK: - Lifecycle

    func beginQuiescing() {
        ownedTasks.quiesce()
        headerNavigation.quiesce()
        historyEdges.quiesce()
        dictation.beginQuiescing()
    }

    func finishQuiescing() async -> String? {
        let dictationFailure = await dictation.finishQuiescing()
        await ownedTasks.drain()
        await headerNavigation.drain()
        await historyEdges.drain()
        return dictationFailure
    }

    func resumeAfterTermination() {
        ownedTasks.resume()
        headerNavigation.resume()
        historyEdges.resume()
        dictation.resumeAfterTermination()
        if let selectedConversation { observe(selectedConversation) }
        if let currentDraft { target.fileImports.resume(in: currentDraft) }
    }

    func retire() -> [Task<Void, Never>] {
        htmlVisualPreparation.cancelDemand()
        let running = ownedTasks.cancelAll() + headerNavigation.cancel() + historyEdges.cancelReads() + dictation.retire()
            + [changeSummary?.stop()].compactMap(\.self)
        gallery = nil
        viewer.close()
        return running
    }

    func close() {
        setPresentation(TargetPresentation())
        drafts.requestFlush()
        _ = retire()
        pendingSettings.removeAll()
        pendingSelectionSaves.removeAll()
        pendingSelectionModels.removeAll()
        historyOpenSignpost.abandon(.cancelled)
        cancelResumeConversationLoad()
    }

    // MARK: - HistoryEdgeHost

    var historyReadTarget: HistoryEdgeReader.Target? {
        guard loadingTranscriptID == nil, let thread = activeConversation, thread.id == activeSessionID else { return nil }
        return .init(header: thread, transcriptIdentity: transcriptIdentity, conversationID: currentConversationID)
    }

    var endsAtNewerHistoryEdge: Bool { streamItems.endsAtNewerHistoryEdge }

    var loadedRowCount: Int { streamItems.count }

    func hasHistoryEdge(_ kind: HistoryEdge.Kind) -> Bool {
        streamItems.contains { if case .historyEdge(let edge) = $0 { edge.kind == kind } else { false } }
    }

    func presentsTranscript(_ identity: String) -> Bool {
        transcriptIdentity == identity
    }

    func historyReadFailed(_ message: String) {
        present(.conversation(message))
    }

    func applyConversationSnapshot(_ snapshot: GatewayHistoryService.ConversationSnapshot,
                                   read: ConversationState.HistoryRead, from owner: ConversationSession, source: String) async {
        let session = await conversations.session(conversationID: owner.conversationID, threadID: snapshot.header.id)
        guard target.acceptsWork, session.identity == owner.identity else { return }
        let result = await session.merge(snapshot, read: read)
        guard snapshot.header.id == activeSessionID, session.conversationID == currentConversationID,
              result.revision >= presentedRevision else { return }
        observe(session)
        var header = snapshot.header
        if let current = activeConversation, current.id == header.id { header.retainAncestry(from: current) }
        activeConversation = header
        adoptModelProvider(snapshot.header.modelProvider, threadID: snapshot.header.id)
        await publish(result)
        logger.notice("Conversation observation merged source=\(source) revision=\(result.revision) messages=\(result.messages.count)")
    }

    // MARK: - Composer, send, resume and fork

    var recoverableDictations: [RecoverableDictation] { dictation.recoverable }

    var isPreparingComposerRecording: Bool {
        guard let draft = currentDraft else { return false }
        return dictation.preparingDraftID == draft.id
    }

    var input: String {
        get { composerDocument?.content.expandedText ?? "" }
        set {
            guard target.acceptsWork, let draft = currentDraft else { return }
            drafts.setText(newValue, in: draft)
        }
    }

    var composerDocument: ComposerDocument? {
        currentDraft.map { drafts.document(for: $0) }
    }

    var composerControlInput: String { composerDocument?.controlText ?? "" }

    var composerAttachments: [ComposerAttachment] {
        get { currentDraft?.attachments ?? [] }
        set {
            guard target.acceptsWork, let draft = currentDraft else { return }
            drafts.setAttachments(newValue, in: draft)
        }
    }

    var fileUploads: [UUID: FileAttachmentImports.UploadState] { target.fileImports.uploads }

    var workingDirectory: String? {
        didSet { if oldValue != workingDirectory { followChangeSummary() } }
    }

    var historyEdgeStatus: [HistoryEdge.Kind: HistoryEdge.Status] { historyEdges.status }

    /// A send waits for every file to reach the host: the prompt names paths
    /// the agent will read immediately. A file still copying into staging is
    /// not in the draft yet, so it is counted from the staging ledger.
    var hasUnfinishedFileUploads: Bool {
        return isStagingFiles || !composerAttachments.allSatisfy(\.isReadyToSend)
    }

    var isStagingFiles: Bool {
        currentDraft.map { target.fileImports.isStaging(draftID: $0.id) } ?? false
    }

    func draftMoveIssue(_ draft: ComposerDraft, toHost hostID: UUID) -> String? {
        if draft.document?.isComposing == true || draft.document?.isPasting == true { return "Finish the current text input before moving this draft." }
        if target.fileImports.isStaging(draftID: draft.id) || !draft.attachments.allSatisfy(\.isReadyToSend) {
            return "Finish attaching files before moving this draft."
        }
        if dictation.preparingDraftID == draft.id { return String(localized: "Wait for the recording to finish preparing.") }
        if hostID != self.hostID, draft.document?.recordings.isEmpty == false {
            return String(localized: "This host cannot access the recordings attached to this draft.")
        }
        if hostID != self.hostID, draft.attachments.contains(where: { $0.file != nil }) {
            return "This host cannot access the files attached to this draft."
        }
        return nil
    }

    var composerSendState: ComposerSendState {
        let text = composerControlInput
        return composerSendState(input: text, command: ComposerSlashCommand.parse(text))
    }

    func composerSendState(input: String, command: ComposerSlashCommand.Input) -> ComposerSendState {
        if isUploadingDictationForSend || compaction?.blocksSending == true || composerDocument?.isComposing == true
            || composerDocument?.isPasting == true { return .blocked }
        switch command {
        case .command: return compactionUnavailableReason == nil ? .send : .blocked
        case .incomplete, .unsupported, .unexpectedArguments: return .blocked
        case .message: break
        }
        return blockingUnsteerableTurn(ComposerSendState(
            input: input, hasAttachments: !composerAttachments.isEmpty,
            isPreparingAttachments: isStagingFiles,
            isWorking: isCurrentConversationBusy, canSteer: canSteerCurrentConversation,
            isBlocked: isSendBlocked
        ))
    }

    private func blockingUnsteerableTurn(_ state: ComposerSendState) -> ComposerSendState {
        state == .send && hasManagedTurnInCurrentConversation ? .blocked : state
    }

    private var isSendBlocked: Bool {
        !areConversationSettingsReady || currentConversationDispatchBlock != nil
            || hasUnfinishedFileUploads || selectedModel == nil || missingClaudeGeminiReason != nil
    }

    var canSendDictation: Bool {
        guard target.acceptsWork, acceptsConversationInput, !isPreparingComposerRecording, !isUploadingDictationForSend, compaction?.blocksSending != true,
              composerDocument?.isComposing != true, composerDocument?.isPasting != true, !isStagingFiles else { return false }
        return blockingUnsteerableTurn(ComposerSendState(hasContent: true, isWorking: isCurrentConversationBusy,
                                                         canSteer: canSteerCurrentConversation, isBlocked: isSendBlocked)).canSend
    }

    var hasDispatchableCurrentMessage: Bool {
        composerDocument?.hasContent == true || !composerAttachments.isEmpty
    }

    struct ResolvedDispatchMessage: Sendable {
        enum Content: Sendable {
            case composed(ComposerDocumentContent)
            case questionReply([QuestionReplyEnvelope.Entry])
            case visualText(String)
        }
        let content: Content
        let fileAttachments: [UploadedFile]
        var dictations: [ComposerDictationRestore] = []
    }

    private struct SendHeld: Error {}

    private enum SendAttempt { case connecting, uploadingDictation, held }

    private var sendAttempt: SendAttempt?

    var isUploadingDictationForSend: Bool { sendAttempt == .uploadingDictation }

    var sendProgressNotice: String? {
        switch sendAttempt {
        case .connecting: target.presentation.connectingNotice
        case .uploadingDictation: "Uploading dictation…"
        case .held, nil: nil
        }
    }

    var sendHeldReason: String? {
        sendAttempt == .held ? target.presentation.sendHeldReason : nil
    }

    func clearSendHeld() {
        if sendAttempt == .held { sendAttempt = nil }
    }

    private func connectOnceForSend(_ resolved: ResolvedDispatchMessage, from draft: ComposerDraft) async throws {
        guard !isUploadingDictationForSend else { throw CancellationError() }
        guard !target.isGatewayConnected else { return }
        let attachments = draft.attachments.map(\.id)
        sendAttempt = .connecting
        do {
            try await target.connectNow(within: target.availability.current.hasStoppedAnswering ? .seconds(3) : .seconds(15))
            if sendAttempt == .connecting { sendAttempt = nil }
        } catch where GatewayClient.meansUnreachable(error) {
            if sendAttempt == .connecting { sendAttempt = .held }
            throw SendHeld()
        } catch {
            if sendAttempt == .connecting { sendAttempt = nil }
            throw error
        }
        guard case .composed(let content) = resolved.content else { return }
        guard drafts.document(for: draft).content == content, draft.attachments.map(\.id) == attachments else { throw CancellationError() }
    }

    private func presentSendFailure(_ error: any Error, feedback: (HapticEvent) -> Void) {
        guard !(error is CancellationError) else { return }
        if !(error is SendHeld) { present(.draft(error.localizedDescription)) }
        feedback(.error)
    }

    private struct MessageSaveError: LocalizedError {
        let underlying: Error
        var errorDescription: String? { "Could not save the message: \(underlying.localizedDescription)" }
    }

    func askConversationSearch(_ query: String) {
        let draftID = newChatDraftID
        ownedTasks.start(.searchAsk) { [weak self] in
            guard let self, await self.prepareDraft(), !Task.isCancelled, self.newChatDraftID == draftID,
                  self.activeSessionID == nil, !self.isRetired else { return }
            guard !self.showsUnsentContent else {
                self.present(.conversation("This chat has an unsent draft. Open a new chat before asking an agent to search."))
                return
            }
            self.input = ConversationSearchQuery.agentPrompt(for: query)
            _ = await self.send()
        }
    }

    func send() async -> Bool {
        if ComposerSlashCommand.parse(composerControlInput) != .message { return await sendSlashCommand() }
        return await send(interactionMode: .text)
    }

    var canQueueCurrentMessage: Bool {
        composerSendState == .steer && currentConversationSupportsQueue
    }

    var currentConversationSupportsQueue: Bool {
        activeSessionID.map(target.supportsQueue(threadID:)) ?? false
    }

    func queue() async -> Bool {
        let feedback = target.feedbackForCurrentConversation()
        guard target.acceptsWork, canQueueCurrentMessage, let threadID = activeSessionID, let draft = currentDraft else { return false }
        let resolved = resolvedMessageForDispatch()
        guard isDispatchable(resolved) else { return false }
        guard let admission = drafts.reserveSubmission(of: draft) else { return false }
        defer { drafts.releaseSubmission(admission) }
        clearSendHeld()
        do {
            try await enqueue(resolved, draft: draft, threadID: threadID)
        } catch {
            presentSendFailure(error, feedback: feedback)
            return false
        }
        return true
    }

    private func enqueue(_ resolved: ResolvedDispatchMessage, draft: ComposerDraft, threadID: String) async throws {
        let feedback = target.feedbackForCurrentConversation()
        let conversationID = currentConversationID
        let visualContext = captureVisualContext(pins: draft.attachments.compactMap(\.visualPin))
        let revision = draft.revision
        let model = selectedModel
        try await connectOnceForSend(resolved, from: draft)
        let dictation = try await prepareDictations(resolved, for: model, draft: draft, revision: revision)
        try requirePreparedDraft(draft, revision: revision, model: model, hasDictations: dictation != nil)
        guard let outgoing = drafts.beginSending(draft) else { throw CancellationError() }
        var saved = false
        defer { if !saved { drafts.returnToComposer(outgoing) } }
        let visualBatch = await visualContexts(from: visualContext)
        let contexts = visualBatch.contexts
        let prepared = await Self.prepareDispatch(resolved, contexts: contexts, dictation: dictation)
        let userMessage = ChatMessage(role: .user, text: prepared.body,
                                      attachments: prepared.attachments, inlineContent: prepared.inline, visualContexts: contexts,
                                      dictationDelivery: dictation?.fallbacks, dictationOrdinals: dictation?.ordinals)
        let session = await conversations.session(conversationID: conversationID, threadID: threadID)
        try Task.checkCancellation()
        guard target.acceptsWork else { throw CancellationError() }
        if dictation?.ordinals.isEmpty == false, !target.sendsDictationAudio { throw CancellationError() }
        if currentConversationID == conversationID { observe(session) }
        do { await publish(try await session.submitToQueue(userMessage, input: prepared.input)) }
        catch { throw MessageSaveError(underlying: error) }
        try await committed(userMessage, in: session, conversationID: conversationID, feedback: feedback)
        do { try await session.persistSubmission(userMessage.id) }
        catch { throw MessageSaveError(underlying: error) }
        drafts.submitted(outgoing, conversationID: conversationID)
        logger.notice("queued draft=\(draft.id) message=\(userMessage.id)")
        saved = true
        touches.accepted(visualBatch)
        try await requireDispatchAdmission(userMessage.id, in: session)
        if currentConversationID == conversationID { observe(session) }
        target.dispatcher.queue(messageID: userMessage.id, conversationID: conversationID, threadID: threadID,
                                input: prepared.input)
    }

    func sendQueuedMessageNow(_ message: ChatMessage) {
        guard target.acceptsWork, message.delivery == .queued, areConversationSettingsReady,
              let threadID = activeSessionID, let model = selectedModel else { return }
        target.dispatcher.startQueued(messageID: message.id, conversationID: currentConversationID, threadID: threadID,
                                      settings: turnSettings(model: model))
    }

    func editQueuedMessage(_ message: ChatMessage) {
        guard target.acceptsWork, message.delivery == .queued, let threadID = activeSessionID,
              let draft = currentDraft, let content = message.restorableComposerContent else { return }
        target.dispatcher.editQueued(messageID: message.id, conversationID: currentConversationID, threadID: threadID,
                                     content: content, pins: message.visualContexts.flatMap { context in
            context.pins.map { VisualPin(title: context.title, version: context.version, label: $0.label, selector: $0.selector) }
        }, into: draft)
    }

    func removeMessage(_ message: ChatMessage) {
        switch message.delivery {
        case .queued:
            guard target.acceptsWork, let threadID = activeSessionID else { return }
            target.dispatcher.removeQueued(messageID: message.id, conversationID: currentConversationID, threadID: threadID)
        case .notSent:
            guard let session = selectedConversation else { return }
            let conversationID = currentConversationID
            Task { [target] in
                do { try await session.removeNotSent(message.id) }
                catch { target.presentFailure(error.localizedDescription, conversationID: conversationID) }
            }
        default:
            return
        }
    }

    private func committed(_ userMessage: ChatMessage, in session: ConversationSession, conversationID: UUID,
                           feedback: (HapticEvent) -> Void) async throws {
        try await requireDispatchAdmission(userMessage.id, in: session)
        feedback(.commit)
        if currentConversationID == conversationID, selectedConversation === session {
            #if os(iOS)
            requestTranscriptRow(TranscriptAnchor.bottom, anchor: .bottom, motion: .animated)
            #else
            historyEdges.showLatest()
            requestTranscriptRow(ChatStreamItem.message(userMessage).id, anchor: .top, motion: .animated)
            #endif
        }
    }

    private func requireDispatchAdmission(_ messageID: UUID, in session: ConversationSession) async throws {
        guard !Task.isCancelled, target.acceptsWork else {
            await session.submissionFailed(messageID, failure: .notDispatched)
            throw CancellationError()
        }
    }

    var slashCommandSuggestions: [ComposerSlashCommand] {
        let supportsCompaction = activeSessionID.map { target.supports(.compaction, threadID: $0) }
            ?? target.supports(.compaction, provider: currentAgentProvider)
        return supportsCompaction ? ComposerSlashCommand.suggestions(for: composerControlInput) : []
    }

    var slashCommandError: String? {
        slashCommandError(for: ComposerSlashCommand.parse(composerControlInput))
    }

    func slashCommandError(for command: ComposerSlashCommand.Input) -> String? {
        switch command {
        case .unsupported(let name): "Unknown command \(name). Type / to see available commands."
        case .unexpectedArguments(let command): "Use \(command.invocation) on its own."
        default: nil
        }
    }

    var compactionUnavailableReason: String? {
        guard target.acceptsWork, acceptsConversationInput else { return "This conversation cannot accept commands." }
        guard let threadID = activeSessionID, selectedConversation != nil else { return "Open an existing conversation to compact its context." }
        guard target.supports(.compaction, threadID: threadID) else {
            if target.switchDirectory.header(for: threadID)?.allows(.compact) == false { return ConversationSwitchHeader.actionUnavailable }
            return "Compaction isn't available in \(currentAgentProvider.displayName) chats."
        }
        guard loadingTranscriptID == nil, areConversationSettingsReady else { return "Wait for the conversation to finish loading." }
        guard compaction?.blocksSending != true else { return "Wait for compaction to finish or refresh its status." }
        guard composerAttachments.isEmpty, !isStagingFiles, composerDocument?.isPasting != true else { return "Remove attachments before compacting." }
        guard currentConversationDispatchBlock == nil,
              target.conversationActivity.state(for: threadID, hasManagedTurn: isCurrentConversationBusy) == .idle else {
            return "Compaction is available when this conversation is confirmed idle."
        }
        return nil
    }

    func chooseSlashCommand(_ command: ComposerSlashCommand) { input = command.invocation }

    private func sendSlashCommand() async -> Bool {
        guard case .command(.compact) = ComposerSlashCommand.parse(composerControlInput) else {
            if let message = slashCommandError { present(.conversation(message)) }
            return false
        }
        if let reason = compactionUnavailableReason { present(.conversation(reason)); return false }
        guard let session = selectedConversation, let threadID = activeSessionID, let draft = currentDraft,
              !ownedTasks.isRunning(.compaction), let admission = drafts.reserveSubmission(of: draft) else { return false }
        defer { drafts.releaseSubmission(admission) }
        let revision = draft.revision
        let requestID = UUID()
        let provider = currentAgentProvider
        let exactTarget = target
        let exactGateway = target.gatewayClient
        let conversationID = currentConversationID
        guard await session.beginCompaction(requestID) else { return false }
        await publish(await session.snapshot())
        var acknowledged = false
        ownedTasks.start(.compaction) { [weak self] in
            guard let self else { return }
            do {
                guard !Task.isCancelled, exactTarget.acceptsWork, currentConversationID == conversationID,
                      activeSessionID == threadID, selectedConversation === session else {
                    await session.compactionRequestFailed(requestID, message: "Compaction was canceled before it started.", deliveryUncertain: false)
                    return
                }
                try await exactGateway.compactThread(threadID: threadID, provider: provider)
                acknowledged = true
                if target.acceptsWork, draft.revision == revision {
                    drafts.setText("", in: draft)
                    drafts.requestFlush()
                }
            } catch {
                let uncertain: Bool
                if let failure = error as? GatewayRPCFailure { uncertain = failure.kind == .compactionDeliveryUncertain }
                else if error is GatewayClient.CompactionPreparationFailure { uncertain = false }
                else if let clientError = error as? GatewayClient.ClientError, case .serverError = clientError { uncertain = false }
                else { uncertain = true }
                await session.compactionRequestFailed(requestID, message: error.localizedDescription, deliveryUncertain: uncertain)
            }
            await publish(await session.snapshot())
        }
        await ownedTasks.value(.compaction)
        return acknowledged
    }

    func refreshCompactionStatus() {
        guard !ownedTasks.isRunning(.compaction), !ownedTasks.isRunning(.compactionStatus),
              let session = selectedConversation, let threadID = activeSessionID,
              let current = compaction, current.blocksSending else { return }
        let exactTarget = target
        let exactGateway = target.gatewayClient
        let conversationID = currentConversationID
        ownedTasks.start(.compactionStatus) { [weak self] in
            guard let self, let read = historyEdges.reloadTail() else { return }
            await read.value
            guard !Task.isCancelled, exactTarget.acceptsWork, selectedConversation === session,
                  currentConversationID == conversationID, activeSessionID == threadID,
                  historyEdges.status[.newer] != .failed else { return }
            do {
                let observedAt = Date.now
                let snapshot = try await exactGateway.readActiveTurns()
                guard !Task.isCancelled, exactTarget.acceptsWork, selectedConversation === session,
                      currentConversationID == conversationID, activeSessionID == threadID,
                      compaction?.requestID == current.requestID, !ownedTasks.isRunning(.compaction) else { return }
                exactTarget.applyActivity(snapshot, observedAt: observedAt)
                let fresh = ConversationActivity(snapshot: snapshot, harnesses: exactTarget.switchDirectory.switchedCoverageHarnesses)
                guard snapshot.canConfirmInactivity(for: threadID, switched: exactTarget.switchedConversation(threadID: threadID)),
                      fresh.state(for: threadID) == .idle,
                      fresh.dispatchBlock(for: threadID) == nil else { return }
                await session.compactionIdleConfirmed(requestID: current.requestID, turnID: current.turnID)
                await publish(await session.snapshot())
            } catch {
                guard !Task.isCancelled, exactTarget.acceptsWork, selectedConversation === session else { return }
                present(.conversation("Could not refresh compaction status: \(error.localizedDescription)"))
            }
        }
    }

    private func send(interactionMode: CodexInteractionMode) async -> Bool {
        let feedback = target.feedbackForCurrentConversation()
        guard target.acceptsWork, acceptsConversationInput, composerSendState.canSend, let draft = currentDraft else { return false }
        let resolved = resolvedMessageForDispatch()
        guard isDispatchable(resolved) else { return false }
        guard let admission = drafts.reserveSubmission(of: draft) else { return false }
        defer { drafts.releaseSubmission(admission) }
        clearSendHeld()
        do {
            try await dispatch(resolved, draft: draft, interactionMode: interactionMode)
        } catch {
            presentSendFailure(error, feedback: feedback)
            return false
        }
        return true
    }

    /// Shows the local user row at once, saves it, then hands the message to
    /// the running turn or a new turn. Only composed messages consume the composer draft.
    @discardableResult
    func dispatch(_ resolved: ResolvedDispatchMessage, draft: ComposerDraft,
                  interactionMode: CodexInteractionMode, expectedQuestionVersion: QuestionVersion? = nil,
                  visualSource: (VisualID, VisualVersion)? = nil, fixing: Bool = false) async throws -> UUID {
        let started = ContinuousClock.now
        refreshReasoningVisibility()
        let settings = try turnSettings()
        let feedback = target.feedbackForCurrentConversation()
        let conversationID = currentConversationID
        let sessionID = activeSessionID
        let pins: [VisualPin]
        if case .composed = resolved.content { pins = draft.attachments.compactMap(\.visualPin) }
        else { pins = [] }
        let visualContext = captureVisualContext(pins: pins, source: visualSource, fixing: fixing)
        let threadTarget: TurnDispatcher.ThreadTarget = sessionID.map { .existing($0) }
            ?? draft.newChat?.forkPoint.map { .fork($0) } ?? .start
        // A send that lands in an already-running turn is a steer, not a new turn.
        let steering = sessionID.flatMap { target.turns.turn(forThread: $0) }.map { turn in
            let context = SteerContext.capture(in: streamItems, turnID: turn.turnID) { message in
                guard let rendered = renderedMessages[message.id] else { return "" }
                return message.markdownSource(rendered: rendered)
            }
            return (turn: turn, context: context)
        }
        let isSteering = steering != nil
        let revision = draft.revision
        try await connectOnceForSend(resolved, from: draft)
        let dictation = try await prepareDictations(resolved, for: settings.model, draft: draft, revision: revision)
        var outgoing: ComposerDraftStore.OutgoingMessage?
        if case .composed = resolved.content {
            try requirePreparedDraft(draft, revision: revision, model: settings.model, hasDictations: dictation != nil)
            guard let message = drafts.beginSending(draft) else { throw CancellationError() }
            outgoing = message
            composerSends += 1
        }
        var saved = false
        defer { if !saved, let outgoing { drafts.returnToComposer(outgoing) } }
        let visualBatch = await visualContexts(from: visualContext)
        let contexts = visualBatch.contexts
        let prepared = await Self.prepareDispatch(resolved, contexts: contexts, dictation: dictation)
        let userMessage = ChatMessage(
            role: .user,
            text: prepared.body,
            attachments: prepared.attachments,
            inlineContent: prepared.inline,
            wasSteered: isSteering,
            canonicalTurnID: steering?.turn.turnID,
            questionReplies: prepared.questionReplies,
            visualContexts: contexts,
            dictationDelivery: dictation?.fallbacks,
            dictationOrdinals: dictation?.ordinals
        )
        let session = await conversations.session(conversationID: conversationID, threadID: sessionID)
        try Task.checkCancellation()
        guard target.acceptsWork else { throw CancellationError() }
        if dictation?.ordinals.isEmpty == false, !target.sendsDictationAudio { throw CancellationError() }
        if currentConversationID == conversationID { observe(session) }
        do { await publish(try await session.submit(userMessage, input: prepared.input, expectedQuestionVersion: expectedQuestionVersion)) }
        catch { throw MessageSaveError(underlying: error) }
        let shown = ContinuousClock.now
        try await committed(userMessage, in: session, conversationID: conversationID, feedback: feedback)
        do { try await session.persistSubmission(userMessage.id) }
        catch { throw MessageSaveError(underlying: error) }
        if let outgoing { drafts.submitted(outgoing, conversationID: conversationID) }
        saved = true
        touches.accepted(visualBatch)
        logger.notice("send shown=\(String(describing: started.duration(to: shown))) saved=\(String(describing: started.duration(to: .now))) steer=\(isSteering) draft=\(draft.id) message=\(userMessage.id)")
        try await requireDispatchAdmission(userMessage.id, in: session)
        if currentConversationID == conversationID { observe(session) }

        let submission = TurnDispatcher.Submission(
            draft: draft, conversationID: conversationID, userMessageID: userMessage.id, input: prepared.input,
            interactionMode: interactionMode, settings: settings)
        if let steering {
            target.dispatcher.steer(submission, outgoing: outgoing, activeTurn: steering.turn, context: steering.context)
        } else {
            target.dispatcher.startTurn(submission, in: threadTarget)
        }
        return userMessage.id
    }

    private func turnSettings() throws -> TurnDispatcher.Settings {
        guard let model = selectedModel else { throw ModelSelectionError.noModelToSend }
        return turnSettings(model: model)
    }

    private func turnSettings(model: ModelOption) -> TurnDispatcher.Settings {
        TurnDispatcher.Settings(model: model, reasoning: reasoningSelection,
                                serviceTier: serviceTierOverride, speedState: speedState,
                                workingDirectory: workingDirectory, selectionRevision: settingsSelectionRevision)
    }

    private func resolvedMessageForDispatch() -> ResolvedDispatchMessage {
        let files = composerAttachments.compactMap { $0.file?.uploaded }
        return ResolvedDispatchMessage(content: .composed(composerDocument?.content ?? .init(runs: [])),
                                      fileAttachments: files, dictations: composerDocument?.dictationRestores ?? [])
    }

    private struct PreparedDictations: Sendable {
        let input: ConversationInput
        let fallbacks: [DictationDelivery]
        let ordinals: [Int]
    }

    private func requirePreparedDraft(_ draft: ComposerDraft, revision: Int, model: ModelOption?, hasDictations: Bool) throws {
        guard hasDictations else {
            if draft.document?.recordings.isEmpty == false { throw CancellationError() }
            return
        }
        try Task.checkCancellation()
        guard currentDraft === draft, !draft.isDiscarded, draft.revision == revision, selectedModel == model, target.acceptsWork else {
            throw CancellationError()
        }
    }

    private func prepareDictations(_ resolved: ResolvedDispatchMessage, for model: ModelOption?,
                                   draft: ComposerDraft, revision: Int) async throws -> PreparedDictations? {
        guard case .composed(let content) = resolved.content, (!content.recordings.isEmpty || resolved.dictations.contains(where: { $0.clip != nil })) else { return nil }
        let mode: DictationInputMode? = target.sendsDictationAudio ? model?.dictationInput : .text
        let supportsAudio = mode == .text ? false : try await target.gatewayClient.connectedDictationAudioSupport()
        var ownsUploadProgress = false
        defer { if ownsUploadProgress && isUploadingDictationForSend { sendAttempt = nil } }
        let fragments = await Self.splitDictations(content, ranges: resolved.dictations)
        var parts: [CodexAppServerV2.UserInput] = []
        var fallbacks: [DictationDelivery] = []
        var ordinals: [Int] = []
        for fragment in fragments {
            try requirePreparedDraft(draft, revision: revision, model: model, hasDictations: true)
            guard let clip = fragment.clip else {
                parts.append(.text(text: fragment.text, textElements: []))
                continue
            }
            if mode != .text, !target.sendsDictationAudio { throw CancellationError() }
            let ordinal = ordinals.count + fallbacks.count
            let action = clip.sendAction(for: mode, gatewaySupportsAudio: supportsAudio,
                                         limitReached: ordinals.count == ConversationInput.maximumDictationClips)
            let reference: DictationUploadReference?
            let reason: String?
            switch action {
            case .upload(let id, let name, let digest):
                if !ownsUploadProgress {
                    guard !isUploadingDictationForSend else { throw CancellationError() }
                    sendAttempt = .uploadingDictation
                    ownsUploadProgress = true
                }
                do {
                    reference = try await target.fileImports.uploadDictation(id: id, fileName: name, sha256: digest)
                    reason = nil
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    logger.error("dictation upload clip=\(id) error=\(type(of: error)) code=\((error as NSError).code)")
                    reference = nil
                    reason = "The recording upload did not finish."
                }
            case .attach(let stored):
                reference = stored
                reason = nil
            case .transcript(let explanation):
                reference = nil
                reason = explanation
            }

            let outcome = reference != nil ? "attached" : reason ?? (mode == .text ? "textModel" : "directOnly")
            logger.notice("dictation send draft=\(draft.id) clip=\(clip.diagnosticID) mode=\(mode?.rawValue ?? "unknown") supportsAudio=\(supportsAudio) outcome=\(outcome)")
            if let reference {
                parts.append(.dictation(text: fragment.text, reference: reference))
                ordinals.append(ordinal)
            } else {
                if fragment.text == ConversationInput.audioOnlyLabel {
                    if !target.sendsDictationAudio {
                        throw DictationError.audioRequired("Turn on Send Dictations as Audio or remove the recording.")
                    }
                    throw DictationError.audioRequired(reason ?? "Choose a model that supports audio or remove the recording.")
                }
                parts.append(.text(text: fragment.text, textElements: []))
                if let reason { fallbacks.append(.init(ordinal: ordinal, mode: .text, reason: reason)) }
            }
        }
        let input = ordinals.isEmpty ? ConversationInput(await Self.encodeComposer(content)) : ConversationInput(parts: parts)
        return .init(input: input, fallbacks: fallbacks, ordinals: ordinals)
    }

    @concurrent
    private static func splitDictations(_ content: ComposerDocumentContent,
                                        ranges: [ComposerDictationRestore]) async -> [(text: String, clip: ComposerDictationClip?)] {
        ComposerDocumentFragment(content: content, dictations: ranges).dispatchParts()
    }

    @concurrent
    private static func encodeComposer(_ content: ComposerDocumentContent) async -> String { content.prompt }

    @concurrent
    private static func prepareDispatch(_ resolved: ResolvedDispatchMessage, contexts: [VisualContext],
                                        dictation: PreparedDictations?) async -> (input: ConversationInput, body: String,
        attachments: [MessageAttachment], inline: InlineMessageContent?, questionReplies: [QuestionReply]?) {
        let prompt: String
        let body: String
        var pasted: [MessageAttachment] = []
        var inline: InlineMessageContent?
        var questionReplies: [QuestionReply]?
        switch resolved.content {
        case .composed(let content):
            prompt = dictation?.input.text ?? content.prompt
            let display = content.asDisplayText
            body = display.runs.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
            pasted = display.pasted.map { MessageAttachment(id: $0.id, content: .text($0.text)) }
            inline = pasted.isEmpty ? nil : InlineMessageContent(display)
        case .questionReply(let entries):
            let replies = entries.map(\.reply)
            prompt = QuestionReplyEnvelope.text(entries: entries)
            body = QuestionReply.displayText(replies)
            questionReplies = replies
        case .visualText(let text):
            prompt = ComposerDocumentContent(runs: [.text(text)]).prompt
            body = text
        }
        let annotated = ((prompt.isEmpty ? [] : [prompt]) + contexts.compactMap(InlinePastedText.visualContext)).joined(separator: "\n\n")
        let text = AttachedFilesPromptBlock.append(to: annotated, paths: resolved.fileAttachments.map(\.path))
        let attachments = pasted + resolved.fileAttachments.map {
                MessageAttachment(id: ChatMessage.deterministicID(for: "file:\($0.path)"), content: .file($0))
            }
        let input: ConversationInput
        if let dictation, !dictation.ordinals.isEmpty {
            var parts = dictation.input.parts
            if text != prompt { parts.append(.text(text: String(decoding: text.utf8.dropFirst(prompt.utf8.count), as: UTF8.self), textElements: [])) }
            input = ConversationInput.compacting(parts).input
        } else {
            input = .init(text)
        }
        return (input, body, attachments, inline, questionReplies)
    }

    private func isDispatchable(_ resolved: ResolvedDispatchMessage) -> Bool {
        let hasText: Bool
        switch resolved.content {
        case .composed(let content):
            hasText = content.runs.contains {
                switch $0 {
                case .text(let text): !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                case .paste, .recording: true
                }
            }
        case .questionReply(let entries): hasText = !entries.isEmpty
        case .visualText(let text): hasText = !text.isEmpty
        }
        return hasText || !resolved.fileAttachments.isEmpty
    }

    func stopTurn(_ turn: RunningTurn) {
        guard target.acceptsWork, turnStopState == .ready(turn) else { return }
        let feedback = target.feedbackForCurrentConversation()
        let followUp = acceptsConversationInput && areConversationSettingsReady ? currentDraft.flatMap { draft in
            selectedModel.map { TurnDispatcher.FollowUp(conversationID: currentConversationID, draft: draft,
                                                        settings: turnSettings(model: $0)) }
        } : nil
        target.dispatcher.stop(turn, followUp: followUp, feedback: feedback)
    }

    @discardableResult
    func openConversation(threadID: String, opening: ConversationSearchOpening? = nil,
                          didOpen: (@MainActor (ChatScreenModel) -> Void)? = nil) -> Task<Void, Never> {
        target.onConversationNavigation?()
        return headerNavigation.open(threadID: threadID, read: { [historyService] in
            try await historyService.readHeader(threadID: $0)
        }, present: { [weak self] thread in
            guard let self else { return }
            resumeConversation(thread, opening: opening)
            didOpen?(self)
        }, failed: { [weak self] in self?.present(.conversation($0.localizedDescription)) })
    }

    func cancelPendingConversationOpen() {
        headerNavigation.cancel()
        if searchResumeID != nil { cancelResumeConversationLoad() }
    }

    #if os(iOS)
    func beginTranscriptVisit() {
        pendingTranscriptRequest = nil
        searchFindRequest = nil
        transcriptReadingPosition = TranscriptReadingPosition()
        if loadingTranscriptID == nil, endsAtNewerHistoryEdge { historyEdges.showLatest() }
    }
    #endif

    func resumeConversation(_ thread: ConversationHeader, opening: ConversationSearchOpening? = nil) {
        headerNavigation.cancel()
        let span = PerfBuild.span("switch.resume"); defer { span.end() }
        target.onConversationNavigation?()
        let identity = "\(executionTarget.id)|\(thread.id)"
        let revisiting = opening != nil && openThreadID == thread.id && selectedConversation != nil
        if transcriptIdentity != identity { historyOpenSignpost.begin() }
        dictation.finishForHandOff()
        selectDraft(.thread(thread.id))
        resumeStagedUploads()
        historyEdges.reset()
        cancelResumeConversationLoad()
        dismissAlert()
        activeConversation = thread
        if let cached = thread.switching { target.acceptSwitchHeader(cached, authoritative: false) }
        setActiveSessionID(thread.id)
        adoptModelProvider(thread.modelProvider, threadID: thread.id)
        showKnownSettings(of: thread)
        if transcriptIdentity != identity { showTranscript(identity: identity, threadID: thread.id) }
        searchFindRequest = nil
        if pendingTranscriptRequest?.highlighted == true { pendingTranscriptRequest = nil }
        let loadID = beginResumeLoad(threadID: thread.id)
        searchResumeID = opening == nil ? nil : loadID
        if !thread.cwd.isEmpty { updateWorkingDirectory(thread.cwd) }
        let settingsRevision = settingsSelectionRevision
        startResumeLoad { [weak self] in
            guard let self else { return .superseded }
            #if os(macOS) && RC_PERF_HARNESS
            if let fixture = self.target.switchFixtures[thread.id] {
                await self.adopt(fixture.session)
                guard self.isCurrentResumeLoad(loadID, threadID: thread.id) else { return .superseded }
                do {
                    try await fixture.session.restore()
                    await self.publish(await fixture.session.snapshot())
                    guard self.isCurrentResumeLoad(loadID, threadID: thread.id) else { return .superseded }
                    self.finishResumeLoad()
                    return .loaded
                } catch { return .failed(error) }
            }
            #endif
            let id = await self.target.sessionIndex.conversationID(for: thread.id) ?? ChatMessage.deterministicID(for: thread.id)
            let previous = await self.target.conversationWarmer.prepareOpening(threadID: thread.id)
            guard !Task.isCancelled, self.isCurrentResumeLoad(loadID, threadID: thread.id) else { return .superseded }
            let session = await self.conversations.session(conversationID: id, threadID: thread.id)
            guard self.isCurrentResumeLoad(loadID, threadID: thread.id) else { return .superseded }
            if previous !== session { self.target.conversationWarmer.invalidate(thread.id) }
            await self.adopt(session)
            guard self.isCurrentResumeLoad(loadID, threadID: thread.id) else { return .superseded }
            return await self.loadResumeConversation(thread, session: session, retained: previous === session,
                loadID: loadID, settingsRevision: settingsRevision, opening: opening, revisiting: revisiting)
        }
    }

    private func loadResumeConversation(_ thread: ConversationHeader, session: ConversationSession, retained: Bool,
                                        loadID: UUID, settingsRevision: UInt64, opening: ConversationSearchOpening?, revisiting: Bool) async -> ResumeOutcome {
        let operation = AppPerformanceDiagnostics.shared.beginHistory(.opening, threadID: thread.id)
        async let settings = restoreConversationSettings(thread, loadID: loadID, revision: settingsRevision)
        var failure: (any Error)?
        do {
            try await session.restore()
            await publish(await session.snapshot())
            try checkResumeLoad(loadID, threadID: thread.id)
            let location = try await loadOpeningHistory(thread, session: session, retained: retained,
                loadID: loadID, opening: opening, revisiting: revisiting)
            if let location {
                try await revealLocatedHistory(location, findTerm: opening?.findTerm, session: session, loadID: loadID)
            }
            target.dispatcher.reconcileQueue(threadID: thread.id)
            if isCurrentResumeLoad(loadID, threadID: thread.id), contextWindowUsage == nil {
                recordTokenUsage(await session.validTokenUsage(), threadID: thread.id)
            }
            await target.sessionIndex.record(sessionID: thread.id, conversationID: session.conversationID)
        } catch {
            if isCurrentResumeLoad(loadID, threadID: thread.id) {
                if !GatewayHistoryService.defersRead(error) { present(.conversation(error.localizedDescription)) }
                failure = error
            }
        }
        let refreshed = await settings
        guard isCurrentResumeLoad(loadID, threadID: thread.id) else {
            AppPerformanceDiagnostics.shared.finishHistory(operationID: operation)
            return .superseded
        }
        finishResumeLoad()
        target.synchronizeConversationActivity()
        if failure != nil { historyEdges.retainFailedOpening() }
        else { historyEdges.prefetchEarlier() }
        if messages.isEmpty { historyOpenSignpost.abandon(failure == nil ? .empty : .failed) }
        AppPerformanceDiagnostics.shared.finishHistory(operationID: operation)
        await conversations.evictIdle(keeping: target.presentedConversationIDs)
        target.warmConversationsIfIdle()
        if let refreshed, let source = refreshed.forkedFromThreadID {
            await target.conversationList.recordForkOrigin(threadID: refreshed.id, source: source)
        }
        return failure.map(ResumeOutcome.failed) ?? .loaded
    }

    private func checkResumeLoad(_ loadID: UUID, threadID: String) throws {
        guard isCurrentResumeLoad(loadID, threadID: threadID) else { throw CancellationError() }
    }

    private func loadOpeningHistory(_ thread: ConversationHeader, session: ConversationSession, retained: Bool,
                                    loadID: UUID, opening: ConversationSearchOpening?,
                                    revisiting: Bool) async throws -> ConversationSearchLocation? {
        if !revisiting {
            let stored = await session.beginHistoryRead()
            if !stored.holdsLatest, let cached = await historyService.cachedConversation(header: thread) {
                try checkResumeLoad(loadID, threadID: thread.id)
                await applyConversationSnapshot(cached, read: stored, from: session, source: "disk")
            }
        }
        try checkResumeLoad(loadID, threadID: thread.id)
        let followed = retained && target.launchReadThreadID != thread.id
        if !followed, target.switchDirectory.replaysFromGatewayHistory(threadID: thread.id) {
            await target.replayOpenedGatewayTurn(threadID: thread.id, owner: session)
            try checkResumeLoad(loadID, threadID: thread.id)
        }
        target.finishLaunchRead(of: thread.id)
        let observed = target.conversationWarmer.observation(threadID: thread.id, revision: thread.updatedAt)
        let read = await session.beginHistoryRead()
        try checkResumeLoad(loadID, threadID: thread.id)
        let bypassCache = target.conversationWarmer.needsRead(threadID: thread.id, revision: thread.updatedAt)
        let snapshot: GatewayHistoryService.ConversationSnapshot?
        let location: ConversationSearchLocation?
        if let opening {
            let fallback: GatewayHistoryService.SearchFallback = revisiting ? .keepCurrentWindow
                : .openTail(base: read.base, bypassCache: bypassCache)
            let opened = try await historyService.openSearchHit(header: thread, itemKey: opening.itemKey, fallback: fallback)
            snapshot = opened.snapshot
            location = opened.location
        } else {
            snapshot = try await historyService.openTail(header: thread, base: read.base, bypassCache: bypassCache)
            location = nil
        }
        try checkResumeLoad(loadID, threadID: thread.id)
        if let snapshot {
            logger.notice("Conversation opening thread=\(thread.id) retained=\(retained) source=\(String(describing: snapshot.source))")
            await applyConversationSnapshot(snapshot, read: read, from: session, source: String(describing: snapshot.source))
            try checkResumeLoad(loadID, threadID: thread.id)
            if snapshot.window.newer == nil {
                target.conversationWarmer.readSucceeded(threadID: thread.id, observation: observed)
            }
        }
        return location
    }

    private func revealLocatedHistory(_ location: ConversationSearchLocation, findTerm: String?,
                                      session: ConversationSession, loadID: UUID) async throws {
        let reveal = await location.reveal(in: streamItems)
        try checkResumeLoad(loadID, threadID: location.threadId)
        guard let reveal else { return }
        if let group = reveal.groupToExpand {
            let expanded = await session.expandGroupForSearch(group)
            try checkResumeLoad(loadID, threadID: location.threadId)
            await publish(expanded)
            try checkResumeLoad(loadID, threadID: location.threadId)
        }
        revealTranscriptRow(reveal.rowID, highlighted: true)
        if let findTerm { searchFindRequest = .init(term: findTerm, rowID: reveal.rowID) }
    }

    func forkConversation(_ thread: ConversationHeader) async {
        await fork(threadID: thread.id, through: nil, serviceTier: forkServiceTier(for: thread.id))
    }

    func forkServiceTier(for threadID: String) -> CodexAppServerV2.ServiceTierOverride? {
        threadID == activeSessionID ? serviceTierOverride : nil
    }

    func forkConversation(from message: ChatMessage) async {
        guard let boundary = forkBoundaries[message.id], let sessionID = activeSessionID else { return }
        await fork(threadID: sessionID, through: boundary, serviceTier: serviceTierOverride)
    }

    private func fork(threadID: String, through boundary: ForkBoundary?,
                      serviceTier: CodexAppServerV2.ServiceTierOverride?) async {
        guard target.supports(.fork, threadID: threadID) else {
            present(.conversation(ConversationSwitchHeader.actionUnavailable))
            return
        }
        let feedback = target.feedbackForCurrentConversation()
        do {
            let response = try await target.gatewayClient.forkThread(threadID: threadID, through: boundary, serviceTier: serviceTier)
            if AgentProvider.provider(forThreadID: response.thread.id) == .claude {
                await target.metadataService.sync()
            }
            let header = await ConversationHeader.prepare(response.thread)
            feedback(.success)
            resumeConversation(header)
            await target.conversationList.record(header)
        } catch {
            present(.conversation(error.localizedDescription))
            if !(error is CancellationError) { feedback(.error) }
        }
    }

    func prepareEditAsFork(_ message: ChatMessage) async -> UnsentDraftAddress? {
        guard target.acceptsWork, let base = editBases[message.id], let threadID = activeSessionID,
              let content = message.restorableComposerContent else { return nil }
        let forkPoint: NewChatSetup.ForkPoint? = switch base {
        case .threadStart: nil
        case .afterTurn(let turnID): NewChatSetup.ForkPoint(threadID: threadID, lastTurnID: turnID)
        }
        let address = UnsentDraftAddress(target: executionTarget, draftID: UUID())
        let answered = await answeringSelection(of: message, in: threadID)
        let setup = NewChatSetup(workingDirectory: workingDirectory, modelID: answered?.model ?? selectedModel?.id,
                                 reasoning: answered.map(\.reasoning) ?? reasoningSelection,
                                 speed: answered.map(\.speed) ?? speedState.selection, forkPoint: forkPoint)
        guard let draft = await drafts.draft(for: .newChat(address.draftID)), target.acceptsWork else { return nil }
        drafts.setNewChatSetup(setup, in: draft)
        drafts.setContent(content, in: draft)
        return address
    }

    private func answeringSelection(of message: ChatMessage, in threadID: String) async -> ConversationSwitchHeader.Selection? {
        guard target.switchedConversation(threadID: threadID) != nil, let turnID = message.canonicalTurnID else { return nil }
        do {
            return try await target.gatewayClient.answeringSelection(threadID: threadID, turnID: turnID)
        } catch {
            logger.notice("Could not read who answered turn=\(turnID) thread=\(threadID): \(error.localizedDescription)")
            return nil
        }
    }

    private var draftForkPoint: NewChatSetup.ForkPoint? {
        activeSessionID == nil ? currentDraft?.newChat?.forkPoint : nil
    }

    var shownDraftForkSource: ConversationAddress? {
        draftForkPoint.map { ConversationAddress(hostID: hostID, threadID: $0.threadID) }
    }

    var newChatDestination: ComposerDraftStore.Destination { .newChat(newChatDraftID) }

    var shownNewChatDraft: UUID? {
        guard openThreadID == nil, draftDestination == newChatDestination,
              currentDraft.map({ $0.destination == newChatDestination.key }) ?? true else { return nil }
        return newChatDraftID
    }

    var showsUnsentContent: Bool {
        shownNewChatDraft != nil && currentDraft.map(drafts.hasContent) == true
    }

    func startNewConversation() {
        let shown = drafts.cachedDraft(for: newChatDestination)
        let isOccupied = shown.map { drafts.hasContent($0) || $0.newChat?.forkPoint != nil }
            ?? drafts.unsentDrafts.contains { $0.id == newChatDraftID }
        if isOccupied || target.voice.isRecording || target.voice.isTranscribing {
            newChatDraftID = UUID()
        }
        showNewChatDraft()
    }

    func startNewConversation(in directory: String) {
        openUnsentDraft(UUID())
        workingDirectory = directory
        chooseNewChatSetup()
    }

    func releaseNewChatDraft() {
        let wasShown = shownNewChatDraft != nil
        newChatDraftID = UUID()
        if wasShown { showNewChatDraft() }
    }

    func openUnsentDraft(_ id: UUID) {
        guard shownNewChatDraft != id else { return }
        newChatDraftID = id
        showNewChatDraft()
    }

    func suggestWorkingDirectory(_ path: String) {
        guard shownNewChatDraft != nil, !showsUnsentContent, draftForkPoint == nil else { return }
        updateWorkingDirectory(path)
        recordNewChatSetup()
    }

    private func showNewChatDraft() {
        headerNavigation.cancel()
        target.onConversationNavigation?()
        dictation.finishForHandOff()
        selectDraft(newChatDestination)
        resumeStagedUploads()
        historyEdges.reset()
        historyOpenSignpost.abandon(.cancelled)

        logger.info("clear chat start summary=\(self.debugChatStateSummary())")
        cancelResumeConversationLoad()
        dismissAlert()

        beginNewChat()
        pickerSelection.markReady()
        if let draft = currentDraft, draft.newChat != nil { adoptSetup(of: draft) } else { refreshNewChatDefaults() }
        resetRendering()
        logger.info("clear chat complete summary=\(self.debugChatStateSummary())")
    }

    private var newChatSetup: NewChatSetup {
        let modelID: String? = if let selectedModel { selectedModel.id }
            else if case .unavailable(let modelID, _) = newChatModelSource { modelID } else { nil }
        return NewChatSetup(workingDirectory: workingDirectory, modelID: modelID, reasoning: reasoningSelection,
                            speed: speedState.selection, forkPoint: currentDraft?.newChat?.forkPoint)
    }

    private func chooseNewChatSetup() {
        setupChoices &+= 1
        recordNewChatSetup()
    }

    private func recordNewChatSetup() {
        guard activeSessionID == nil, let draft = currentDraft,
              ComposerDraftStore.Destination.isNewChat(key: draft.destination) else { return }
        drafts.setNewChatSetup(newChatSetup, in: draft)
    }

    private func recordBlankNewChatSetup() {
        if !showsUnsentContent { recordNewChatSetup() }
    }

    private func adoptSetup(of draft: ComposerDraft) {
        guard activeSessionID == nil else { return }
        if let setup = draft.newChat {
            if setup != newChatSetup { applyNewChatSetup(setup) }
        } else {
            recordNewChatSetup()
        }
    }

    private func applyNewChatSetup(_ setup: NewChatSetup) {
        if let directory = setup.workingDirectory { updateWorkingDirectory(directory) }
        guard let modelID = setup.modelID else { return refreshNewChatDefaults() }
        guard !adoptSettings(modelID: modelID, reasoning: setup.reasoningSelection ?? reasoningSelection,
                             speedState: .selection(setup.speed), source: .draftSetup) else { return }
        if case .unavailable(let unavailable, _) = newChatModelSource, unavailable == modelID { return }
        refreshNewChatDefaults()
    }

    /// Called by the transcript when it appears and when message rows scroll
    /// into view; closes a pending chat-open interval.
    func markTranscriptFirstAppear() {
        guard !messages.isEmpty else { return }
        historyOpenSignpost.contentVisible()
        #if RC_PERF_HARNESS
        #if os(iOS)
        if let openThreadID { PerfHarness.shared.transcriptAppeared(host: hostID, thread: openThreadID) }
        #endif
        #endif
    }

    func toggleTimeline(jobID: String) {
        guard let session = selectedConversation else { return }
        Task { await session.toggleGroup(jobID) }
    }

    func debugChatStateSummary() -> String {
        let activeSession = activeSessionID ?? "nil"
        let activeConversationID = activeConversation?.id ?? "nil"
        let loading = loadingTranscriptID ?? "nil"
        let activeTurns = target.turns.trackedThreadIDs.sorted().joined(separator: ",")
        return "conversation=\(currentConversationID.uuidString) activeSession=\(activeSession) activeConversation=\(activeConversationID) loading=\(loading) messages=\(messages.count) jobs=\(target.turns.jobs.count) activeTurns=[\(activeTurns)] dispatchedTurns=\(target.turns.dispatchedTurns.count)"
    }

    func micTapStart() {
        dictation.beginCapture(into: currentDraft, mode: selectedModel?.dictationInput)
    }

    func micTapStartAsync() async {
        let feedback = target.feedbackForCurrentConversation()
        do {
            try await target.voice.startAsync()
        } catch {
            guard !(error is CancellationError) else { return }
            target.voiceError = error.localizedDescription
            feedback(.error)
        }
    }

    func micTapStopImmediate() {
        dictation.markStopRequested(in: currentDraft, mode: selectedModel?.dictationInput)
    }

    func micTapStopAsync() async {
        await dictation.finish(feedback: target.feedbackForCurrentConversation())
    }

    func finishHeldDictation() async -> HeldDictationOutcome {
        let sends = composerSends
        guard case .spoken(let draft) = await dictation.finish(feedback: target.feedbackForCurrentConversation()),
              !Task.isCancelled, draft === currentDraft, sends == composerSends, !target.voice.isRecording else { return .unsent }
        return .readyToSend
    }

    func transcribeRecoverableDictation(_ id: UUID) {
        guard target.acceptsWork, let draft = currentDraft else { return }
        dictation.transcribe(id, into: draft, mode: selectedModel?.dictationInput, feedback: target.feedbackForCurrentConversation())
    }

    func deleteRecoverableDictation(_ id: UUID) {
        dictation.delete(id, feedback: target.feedbackForCurrentConversation())
    }

    func updatePastedText(_ text: String, attachmentID: UUID, in draft: ComposerDraft) {
        guard target.acceptsWork else { return }
        drafts.updatePastedText(text, attachmentID: attachmentID, in: draft)
    }

    func removeAttachment(_ attachment: ComposerAttachment) {
        guard composerAttachments.contains(where: { $0.id == attachment.id }) else { return }
        if attachment.visualPin != nil {
            composerAttachments.removeAll { $0.id == attachment.id }
            target.feedbackForCurrentConversation()(.buttonPress)
            return
        }
        if attachment.text == nil {
            target.fileImports.remove(attachment)
        }
        composerAttachments.removeAll { $0.id == attachment.id }
        target.feedbackForCurrentConversation()(.commit)
    }

    func handlePickedMedia(_ items: [PhotosPickerItem], for draft: ComposerDraft) {
        importFiles(items.map(DeferredImportFile.photo), for: draft)
    }

    func importFiles(_ files: [DeferredImportFile], for draft: ComposerDraft) {
        guard target.acceptsWork, !files.isEmpty else { return }
        let batch = AttachmentFeedbackBatch(count: files.count, feedback: attachmentFeedback(for: draft))
        target.fileImports.add(files, to: draft, onStaged: batch.finish, onUploadFailure: batch.uploadFailed)
    }

    func attachmentFeedback(for draft: ComposerDraft) -> (HapticEvent) -> Void {
        let feedback = target.feedbackForCurrentConversation()
        let isCurrentDraft = currentDraft === draft
        return { [weak self, weak draft] event in
            guard let self, let draft, isCurrentDraft, self.currentDraft === draft else { return }
            feedback(event)
        }
    }

    func handlePickedFiles(_ urls: [URL], for draft: ComposerDraft) {
        importFiles(urls.map { url in .borrowed { url } }, for: draft)
    }

    func receiveSharedItems(_ id: UUID) {
        guard target.acceptsWork else { return }
        let destination = draftDestination
        ownedTasks.start(.sharedItems(id)) { [weak self] in
            guard let self, await self.prepareDraft(destination), let draft = self.currentDraft else { return }
            await self.updateWorkingDirectoryToRemoteHome(preferCachedHomePath: true)
            guard !Task.isCancelled else { return }
            do {
                guard let inbox = FileManager.default
                    .containerURL(forSecurityApplicationGroupIdentifier: RemoteCoderAppGroup.identifier)
                    .map(SharedItemsInbox.init(appGroupContainer:)) else { throw SharedItemsInbox.Unavailable() }
                self.attach(try await inbox.claim(id, into: FileManager.default.temporaryDirectory.appending(path: "SharedItems")), to: draft)
            } catch {
                self.present(.attachments("Could not add the shared items: \(error.localizedDescription)"))
            }
        }
    }

    #if os(iOS)
    func attachCameraPhoto(_ photo: CameraPhoto, to draft: ComposerDraft) {
        importFiles([.inOwnDirectory { [weak self] in
            let file = try await photo.writeFile()
            do {
                try await CameraPhoto.saveToPhotos(file)
            } catch {
                self?.present(.attachments("Could not save the photo to your camera roll: \(error.localizedDescription)"))
            }
            return file
        }], for: draft)
    }
    #endif

    private func attach(_ claim: SharedItemsInbox.Claim, to draft: ComposerDraft) {
        guard target.acceptsWork else { return }
        importFiles(claim.files.map { file in .inOwnDirectory { file } }, for: draft)
        insertPastedText(claim.text.joined(separator: "\n"), into: draft)
    }

    var acceptsReviewComments: Bool {
        target.acceptsWork && acceptsConversationInput && currentDraft != nil
    }

    func insertReviewComments(_ text: String) -> Bool {
        guard acceptsReviewComments, let draft = currentDraft else { return false }
        insertPastedText(text, into: draft)
        return true
    }

    private func insertPastedText(_ raw: String, into draft: ComposerDraft) {
        switch ComposerPastedText(raw) {
        case .attachment(let text): drafts.setAttachments(draft.attachments + [.text(text)], in: draft)
        case .inline(let text): drafts.document(for: draft).edit(.insert(.init(runs: [.text(text)])))
        case nil: break
        }
    }

    func retryUpload(_ attachmentID: UUID) {
        guard target.acceptsWork, let draft = currentDraft,
              let attachment = draft.attachments.first(where: { $0.id == attachmentID }) else { return }
        let feedback = attachmentFeedback(for: draft)
        target.fileImports.retry(attachment, in: draft, onUploadFailure: { feedback(.error) })
    }

    func resumeStagedUploads() {
        guard target.acceptsWork, let draft = currentDraft else { return }
        target.fileImports.resume(in: draft)
    }

    func handlePasteFromClipboard(_ paste: Pasteboard.Content) -> Bool {
        guard target.acceptsWork else { return false }
        let attached = attachPastedContent(paste)
        #if os(macOS)
        if let text = paste.inlineText { composerDocument?.edit(.insert(.init(runs: [.text(text)]))) }
        #endif
        return attached
    }

    func attachPastedContent(_ paste: Pasteboard.Content) -> Bool {
        guard acceptsAttachments, let draft = currentDraft else { return false }
        #if os(iOS)
        importFiles(paste.files, for: draft)
        if paste.hasUnsupportedItems {
            present(.attachments(String(localized: "Some clipboard content couldn’t be pasted.")))
        }
        guard !paste.text.isEmpty, let document = composerDocument else { return !paste.files.isEmpty }
        document.enqueuePaste { [weak self, loaders = paste.text] in
            let revision = document.revision
            let selection = document.selection
            var strings: [String] = []
            var failure: Error?
            for load in loaders {
                guard !Task.isCancelled else { return }
                do { strings.append(try await load()) }
                catch { failure = error }
            }
            guard !Task.isCancelled, let self, target.acceptsWork, !draft.isDiscarded, !document.isRetired else { return }
            if document.revision != revision || document.selection != selection {
                failure = ComposerDocument.EditError.changedRange
            } else if !strings.isEmpty {
                insertPastedText(strings.joined(separator: "\n"), into: draft)
            }
            if let failure, currentDraft === draft, alert == nil {
                present(.attachments(failure.localizedDescription))
            }
        }
        return false
        #else
        if !paste.fileURLs.isEmpty { handlePickedFiles(paste.fileURLs, for: draft) }
        importFiles(paste.images.map { image in .inOwnDirectory { try await AgentImageFiles.write(image) } }, for: draft)
        if case .attachment(let text) = paste.text { composerAttachments.append(.text(text)) }
        return paste.hasAttachments
        #endif
    }

    func updateWorkingDirectory(_ path: String) {
        workingDirectory = path
        HostPreferences.setWorkingDirectory(path, hostID: hostID, defaults: target.chatDefaults)
    }

    func selectWorkingDirectory(_ path: String, ifStillShowing contextID: UUID) {
        guard currentConversationID == contextID else { return }
        selectWorkingDirectory(path)
    }

    func selectWorkingDirectory(_ path: String) {
        let selectedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard selectedPath.isEmpty == false else { return }

        let currentPath = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let didChangeDirectory = currentPath != selectedPath

        if didChangeDirectory, shownNewChatDraft == nil || draftForkPoint != nil {
            startNewConversation()
        }
        updateWorkingDirectory(selectedPath)
        chooseNewChatSetup()
    }

    func prepareVoiceModeWorkingDirectory(startsFreshChat: Bool) async {
        guard !target.realtimeVoice.isActive else { return }
        if startsFreshChat || workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            await updateWorkingDirectoryToRemoteHome(preferCachedHomePath: startsFreshChat)
        }
    }

    func updateWorkingDirectoryToRemoteHome(preferCachedHomePath: Bool = false) async {
        let conversationID = currentConversationID
        if preferCachedHomePath, let known = target.remoteHomePath {
            updateWorkingDirectory(known)
            recordBlankNewChatSetup()
            return
        }
        target.directories.startIfNeeded()
        guard let resolved = try? await target.directories.resolveHomePath(),
              currentConversationID == conversationID, isRetired == false else { return }
        updateWorkingDirectory(resolved)
        recordBlankNewChatSetup()
    }

    /// A host the user has never picked a directory for gets its own remote home,
    /// not another machine's repository path: the picker used to disappear
    /// entirely when this stayed nil, which made Claude dispatch impossible.
    func adoptRemoteHomeAsWorkingDirectoryIfUnset() {
        guard isRetired == false else { return }
        guard workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else { return }
        guard let home = target.remoteHomePath else { return }
        updateWorkingDirectory(home)
        recordBlankNewChatSetup()
    }

    func openFileURL(_ url: URL, transition: HostFileTransition?, presentationScope: UUID?) -> OpenURLAction.Result {
        guard let origin = fileOrigin(presentationScope: presentationScope) else { return .discarded }
        return fileOpener.open(url, origin: origin, relativeTo: workingDirectory, transition: transition)
    }

    func openEmbeddedFile(_ file: EmbeddedFileRequest, frame: HostFileTransition.Frame?, presentationScope: UUID?) {
        guard let origin = fileOrigin(presentationScope: presentationScope) else { return }
        fileOpener.open(file, origin: origin, frame: frame)
    }

    private func fileOrigin(presentationScope: UUID?) -> HostFileOrigin? {
        guard target.acceptsWork, presentation.presented else { return nil }
        return HostFileOrigin(hostID: hostID,
            conversationID: currentConversationID, transcriptID: transcriptIdentity,
            workingDirectory: workingDirectory, hostName: target.hostDisplayName, presentationScope: presentationScope)
    }

    var htmlVisualDocuments: HTMLVisualDocumentStore { target.hostServices.htmlVisualDocuments }
    var htmlVisualRenderer: HTMLVisualRenderer { target.hostServices.htmlVisualRenderer }

    var imagePreviews: HostImagePreviews { target.hostServices.imagePreviews }

    func imagePreviewReference(for url: URL) -> HostFileReference? {
        guard let reference = try? HostFileReference.resolve(url: url, hostID: hostID, relativeTo: workingDirectory),
              HostImagePreviews.canPreview(reference) else { return nil }
        return reference
    }

    func cancelResumeConversationLoad() {
        cancelResumeLoad()
        pickerSelection.failUnlessConfirmed(Self.settingsFailure)
    }

    // MARK: - Derived conversation state

    var isCurrentConversationBusy: Bool {
        target.turns.isBusy(conversationID: currentConversationID, threadID: activeSessionID)
    }

    enum ReplyDelivery: Sendable {
        case idle, pending, acknowledged
    }

    var currentReplyDelivery: ReplyDelivery {
        guard isCurrentConversationBusy else { return .idle }
        guard let sessionID = activeSessionID, target.turns.turn(forThread: sessionID) != nil,
              !target.turns.isSteering(threadID: sessionID) else { return .pending }
        return .acknowledged
    }

    var currentConversationActivity: CodexGatewayDaemon.ActivityState? {
        if let id = activeSessionID {
            let state = target.conversationActivity.state(for: id, hasManagedTurn: isCurrentConversationBusy)
            return state == .idle ? nil : state
        }
        return isCurrentConversationBusy ? .working : nil
    }

    var currentConversationChildren: Set<String> {
        activeSessionID.map(target.conversationActivity.childThreadIDs(of:)) ?? []
    }

    var currentConversationDispatchBlock: ConversationActivity.DispatchBlock? {
        return target.conversationActivity.dispatchBlock(for: activeSessionID, hasManagedTurn: hasManagedTurnInCurrentConversation)
    }

    var isTakingOverCurrentConversation: Bool {
        guard let takeOver = target.takeOver else { return false }
        return takeOver.threadID == activeSessionID && takeOver.failure == nil
    }

    var takeOverFailure: String? {
        guard let takeOver = target.takeOver, takeOver.threadID == activeSessionID else { return nil }
        return takeOver.failure
    }

    func takeOverCurrentConversation() {
        guard target.acceptsWork, let sessionID = activeSessionID, currentConversationDispatchBlock == .otherClient else { return }
        target.takeOverConversation(threadID: sessionID)
    }

    var acceptsConversationInput: Bool { drafts.acceptsInput && activeConversation?.acceptsDirectInput != false }

    var agentParent: ConversationAddress? {
        guard let conversation = activeConversation, conversation.id == activeSessionID, conversation.isDelegatedAgent else { return nil }
        return conversation.agentParentAddress(localHostID: hostID)
    }

    var openConversationTitle: String? {
        let list = target.conversationList
        guard let threadID = openThreadID,
              let header = list.header(id: threadID) ?? activeConversation
        else { return nil }
        return ConversationSidebarProjection.title(for: header, pinnedName: list.pinnedName(for: threadID))
    }

    var subagentContext: SubagentContext? {
        guard let parent = agentParent, let conversation = activeConversation else { return nil }
        let list = target.conversationList
        let parentTitle = parent.hostID == hostID ? list.header(id: parent.threadID).map {
            ConversationSidebarProjection.title(for: $0, pinnedName: list.pinnedName(for: $0.id))
        } : nil
        return SubagentContext(threadID: conversation.id,
            title: ConversationSidebarProjection.title(for: conversation, pinnedName: list.pinnedName(for: conversation.id)),
            parent: parent, parentTitle: parentTitle)
    }

    var acceptsAttachments: Bool {
        target.acceptsWork && currentDraft != nil && acceptsConversationInput && currentConversationDispatchBlock != .otherClient
    }

    var canSteerCurrentConversation: Bool {
        hasManagedTurnInCurrentConversation
            && (currentAgentProvider != .antigravity || target.antigravityStatus?.steersRunningTurns == true)
    }

    private var hasManagedTurnInCurrentConversation: Bool {
        acceptsConversationInput && activeSessionID.flatMap { target.turns.turn(forThread: $0) } != nil
    }

    var runningTurn: RunningTurn? {
        activeSessionID.flatMap { threadID in
            target.turns.turn(forThread: threadID).map { RunningTurn(threadID: $0.threadID, turnID: $0.turnID) }
                ?? (compaction?.isActive == true ? compaction?.turnID.map { RunningTurn(threadID: threadID, turnID: $0) } : nil)
        }
    }

    var turnStopState: ComposerStopState {
        guard let turn = runningTurn else { return .hidden }
        return ComposerStopState(runningTurn: turn, isStopping: target.turnStops.isStopping(turn))
    }

    var composerStopState: ComposerStopState { acceptsConversationInput ? turnStopState : .hidden }

    var stopFailure: String? {
        guard let failure = target.turnStops.failure, failure.threadID == activeSessionID else { return nil }
        return failure.message
    }

    // MARK: - Conversation settings

    var pickerSelection: ConversationSettingsSelection

    private static let settingsFailure = "Could not load this conversation’s model settings. Reopen the conversation to retry."

    var settingsSelectionRevision: UInt64 { pickerSelection.revision }

    var isLoadingConversationSettings: Bool { pickerSelection.isLoading }

    var areConversationSettingsReady: Bool { pickerSelection.isReady }

    var showsConversationSettings: Bool { pickerSelection.isShown }

    var pendingSettings: [String: ConversationSettingsUpdate] = [:]

    private var settingsDeferredUntilTurn: [String: String] = [:]

    private enum SettingsFeedback {
        case failure(String)
        case deferred(String)
    }

    private var settingsFeedback: [String: SettingsFeedback] = [:]

    var selectedModel: ModelOption? { pickerSelection.model }

    private enum NewChatModelSource {
        case resolvedDefault(AgentProvider?)
        case chosen
        case unavailable(modelID: String, lookup: NewChatModelLookup)
    }

    @ObservationIgnored private var newChatModelSource = NewChatModelSource.resolvedDefault(nil)

    private var requestedNewChatProvider: AgentProvider? {
        switch newChatModelSource {
        case .resolvedDefault(let provider): provider
        case .chosen: nil
        case .unavailable(let modelID, _): target.modelCatalog.provider(forModelID: modelID)
        }
    }

    var reasoningSelection: ReasoningSelection { pickerSelection.reasoning }

    var speedState: ConversationSpeedState { pickerSelection.fastMode }

    var speedSelection: ConversationSpeed? { pickerSelection.speedSelection }

    var fastModeSelection: Bool? { pickerSelection.fastModeSelection }

    var fastModeEnabled: Bool { fastModeSelection == true && selectedModel?.supportsFastMode == true }

    var currentAgentProvider: AgentProvider {
        activeSessionID.map(target.switchDirectory.nextProvider(threadID:)) ?? selectedModel?.provider ?? .codex
    }

    var missingClaudeGeminiReason: String? {
        guard activeSessionID != nil, selectedModel?.isMissingClaudeGemini == true else { return nil }
        return target.dispatchModelCatalog == nil
            ? "Load this host’s models before sending."
            : "This host no longer offers this Gemini model in Claude Code."
    }

    var newChatModelUnavailableReason: String? {
        guard activeSessionID == nil, selectedModel == nil else { return nil }
        if case .unavailable(let modelID, let lookup) = newChatModelSource {
            switch lookup {
            case .notOffered: return "This host doesn't offer \(modelID). Choose another model."
            case .hostUnavailable(let provider):
                return "A host for \(provider.displayName) is unavailable. Reconnect the host before trying again."
            case .listNotLoaded: break
            case .available: preconditionFailure("An unavailable model lookup cannot contain an available model")
            }
        }
        return target.modelCatalog.newChatUnavailableReason(for: requestedNewChatProvider)
    }

    var serviceTierOverride: CodexAppServerV2.ServiceTierOverride? { pickerSelection.serviceTierOverride }

    @discardableResult
    func acceptThreadTierReadback(_ extra: CodexAppServerV2.ThreadExtra?, threadID: String,
                                  selectionRevision: UInt64) -> Bool {
        guard activeSessionID == threadID, pendingSettings[threadID] == nil else { return false }
        return pickerSelection.acceptTierReadback(extra, expectedRevision: selectionRevision)
    }

    func hasPendingSettings(threadID: String) -> Bool {
        pendingSettings[threadID] != nil
    }

    func selectionIsCurrent(revision: UInt64, threadID: String) -> Bool {
        settingsSelectionRevision == revision && pendingSettings[threadID] == nil
    }

    func rememberConversationSettings() {
        guard let threadID = activeSessionID, areConversationSettingsReady, let selectedModel else { return }
        target.recentConversations.record(.init(model: selectedModel, reasoning: reasoningSelection, speedState: speedState),
            threadID: threadID)
    }

    func showKnownSettings(of thread: ConversationHeader) {
        if let settings = target.recentConversations.settings(threadID: thread.id) {
            pickerSelection.showRecent(model: settings.model, reasoning: settings.reasoning, fastMode: settings.speedState)
        } else {
            pickerSelection.beginLoading()
            guard let known = knownSettings(of: thread) else { return }
            pickerSelection.showUnconfirmed(model: known.model, reasoning: known.reasoning, fastMode: known.speedState)
        }
        refreshReasoningVisibility()
    }

    private func knownSettings(of thread: ConversationHeader) -> RecentConversationCache.Settings? {
        if let selection = target.switchDirectory.header(for: thread.id)?.selection {
            return settings(for: selection)
        }
        guard let modelID = thread.model,
              let model = modelOption(id: modelID, threadID: thread.id, effort: thread.reasoningEffort?.rawValue,
                                      reportedSpeed: nil) else { return nil }
        let reasoning = thread.reasoningEffort.flatMap { ReasoningEffort(rawValue: $0.rawValue) }
            .map(ReasoningSelection.effort) ?? .automatic
        return .init(model: model, reasoning: reasoning, speedState: .readback(nil, remembered: nil))
    }

    private func settings(for selection: ConversationSwitchHeader.Selection) -> RecentConversationCache.Settings? {
        guard let model = target.modelCatalog.option(id: selection.model, provider: selection.provider, modelProvider: nil,
                                                     effort: selection.effort, reportedSpeed: selection.speed) else { return nil }
        return .init(model: model, reasoning: selection.reasoning, speedState: .selection(selection.speed))
    }

    func restoreConversationSettings(_ thread: ConversationHeader, loadID: UUID, revision: UInt64) async -> ConversationHeader? {
        let isCurrent = { self.isCurrentResumeLoad(loadID, threadID: thread.id) && self.settingsSelectionRevision == revision }
        guard isCurrent() else { return nil }
        defer {
            if isCurrent() {
                pickerSelection.failUnlessConfirmed(Self.settingsFailure)
                refreshReasoningVisibility()
            }
        }
        if restorePendingConversationSettings(for: thread.id) { return nil }
        if let cached = target.switchDirectory.header(for: thread.id) { adoptSwitchHeader(cached) }
        do {
            let header = try await target.resolveSwitchHeader(threadID: thread.id)
            guard isCurrent() else { return nil }
            if let header {
                adoptSwitchHeader(header)
                return nil
            }
        } catch {
            guard isCurrent() else { return nil }
            logger.notice("Could not resolve conversation selection thread=\(thread.id): \(error.localizedDescription)")
            return nil
        }
        async let current = target.gatewayClient.readThread(threadID: thread.id, includeTurns: false)
        let saved = await target.metadataService.metadata(for: thread.id)
        guard isCurrent() else { return nil }
        var cachedThread = thread
        cachedThread.extra = nil
        restorePicker(from: cachedThread, saved: saved)
        var refreshed: ConversationHeader?
        do {
            let response = try await current
            let read = await ConversationHeader.prepare(response.thread)
            refreshed = read
            guard isCurrent() else { return read }
            if let header = read.switching {
                target.acceptSwitchHeader(header, authoritative: true)
            } else {
                restorePicker(from: read, saved: saved)
            }
        } catch {
            guard isCurrent() else { return nil }
            logger.notice("Could not refresh conversation settings thread=\(thread.id): \(error.localizedDescription)")
        }
        return refreshed
    }

    func adoptSwitchHeader(_ header: ConversationSwitchHeader) {
        let threadID = header.threadId
        guard activeSessionID == threadID, pendingSettings[threadID] == nil else { return }
        guard let settings = settings(for: header.selection) else { return }
        activeModelProvider = nil
        pickerSelection.observe(model: settings.model, reasoning: settings.reasoning, speedState: settings.speedState)
        refreshReasoningVisibility()
    }

    @discardableResult
    func restorePendingConversationSettings(for threadID: String) -> Bool {
        guard activeSessionID == threadID, let pending = pendingSettings[threadID] else { return false }
        if let model = pendingSelectionModels[threadID] {
            pickerSelection.restore(model: model, reasoning: pending.reasoningSelection, fastMode: pending.speedState)
            refreshReasoningVisibility()
            return true
        }
        guard let option = modelOption(id: pending.model, threadID: threadID, effort: pending.effort,
                                       reportedSpeed: pending.speedState.selection) else { return false }
        pickerSelection.restore(model: option, reasoning: pending.reasoningSelection, fastMode: pending.speedState)
        refreshReasoningVisibility()
        return true
    }

    func restorePicker(from thread: ConversationHeader, saved: ConversationMetadata?) {
        adoptModelProvider(thread.modelProvider, threadID: thread.id)
        let source = pickerSelection.restore(from: thread, saved: saved) {
            modelOption(id: $0, threadID: thread.id, effort: $1, reportedSpeed: $2)
        }
        guard let source, let model = selectedModel else { return }
        logger.notice("Restored conversation settings thread=\(thread.id) model=\(model.id) reasoning=\(self.reasoningSelection.id) speed=\(self.speedSelection?.rawValue ?? "unknown") source=\(source.rawValue)")
    }

    func refreshNewChatDefaults(for provider: AgentProvider? = nil) {
        guard activeSessionID == nil else { return }
        let model = target.modelCatalog.newChatDefault(for: provider, health: target.providerHealth).model
        newChatModelSource = .resolvedDefault(provider)
        let reasoning = NewChatDefaults.reasoningSelection(defaults: target.chatDefaults)
        let fastMode = ConversationSpeedState.selection(NewChatDefaults.speed(defaults: target.chatDefaults))
        pickerSelection.choose(model: model, reasoning: model.map { visibleReasoning(reasoning, for: $0) } ?? reasoning,
                               fastMode: fastMode)
        recordBlankNewChatSetup()
    }

    func providerHealthChanged() {
        guard activeSessionID == nil, case .resolvedDefault(nil) = newChatModelSource,
              target.newChatDefaultModel().model?.id != selectedModel?.id else { return }
        refreshNewChatDefaults()
    }

    func pickerModelOptions(for selection: ModelOption) -> [ModelOption] {
        if let threadID = activeSessionID, target.switchDirectory.header(for: threadID)?.allowsSwitching == true {
            return target.modelCatalog.switchOptions(including: selection)
        }
        return target.modelCatalog.pickerOptions(including: selection, threadModelProvider: activeModelProvider)
    }

    func voicePickerModelOptions(for selection: ModelOption, threadID: String) -> [ModelOption] {
        guard let header = target.switchDirectory.header(for: threadID) else {
            return target.modelCatalog.pickerOptions(including: selection, threadModelProvider: activeModelProvider)
        }
        let options = header.allowsSwitching ? target.modelCatalog.switchOptions(including: selection)
            : target.modelCatalog.pickerOptions(including: selection, threadModelProvider: activeModelProvider)
        return options.filter { $0 == selection || target.supports(.voice, provider: $0.provider) }
    }

    var modelSwitching: ModelSwitchingPresentation? {
        guard let threadID = activeSessionID, let header = target.switchDirectory.header(for: threadID) else { return nil }
        let running = header.distinctActiveExecution.map { active in
            let model = active.model.map {
                target.modelCatalog.option(id: $0, provider: active.provider, modelProvider: nil, effort: nil,
                                           reportedSpeed: nil)?.displayName ?? $0
            } ?? active.provider.settingsTitle
            guard let effort = active.effort else { return model }
            return "\(model) · \(ReasoningEffort(rawValue: effort)?.label ?? effort)"
        }
        let selection = header.selection
        let saved = target.modelCatalog.option(id: selection.model, provider: selection.provider, modelProvider: nil,
                                               effort: nil, reportedSpeed: nil)
        return ModelSwitchingPresentation(provider: selection.provider, modelProvider: saved?.modelProvider?.id,
                                          disabledReason: header.switchDisabledReason, runningModel: running)
    }

    var inputHold: String? {
        activeSessionID.flatMap { target.switchDirectory.header(for: $0)?.inputHold?.message }
    }

    var linkedAutomationCount: Int {
        guard let threadID = activeSessionID, target.switchDirectory.header(for: threadID) != nil else { return 0 }
        return target.linkedAutomationCount(threadID)
    }

    var providerNotice: String? {
        if let threadID = activeSessionID {
            let modelProvider = target.switchDirectory.header(for: threadID) == nil ? activeModelProvider
                : selectedModel?.modelProvider.map { ThreadModelProvider.external(id: $0.id) }
            if let notice = modelProvider?.notice { return notice }
        }
        guard let health = target.providerHealth, let model = selectedModel else { return nil }
        guard activeSessionID == nil else { return health.warning(for: model, isNewChat: false) }
        if case .resolvedDefault(nil) = newChatModelSource, let preferred = target.modelCatalog.preferredProvider,
           let notice = health.switchNotice(preferred: preferred, selected: model.provider) {
            return notice
        }
        return health.warning(for: model, isNewChat: true)
    }

    func applyModelCatalog(for provider: AgentProvider, visibilityBefore: ModelVisibility) {
        if isLoadingConversationSettings, let thread = activeConversation, thread.id == activeSessionID {
            showKnownSettings(of: thread)
            return
        }
        if activeSessionID == nil, case .resolvedDefault(nil) = newChatModelSource {
            refreshNewChatDefaults()
            return
        }
        guard let current = selectedModel else {
            if case .unavailable(let modelID, _) = newChatModelSource {
                guard provider == .codex || target.modelCatalog.provider(forModelID: modelID) == provider else { return }
                _ = adoptSettings(modelID: modelID, reasoning: reasoningSelection, speedState: speedState, source: .draftSetup)
            } else {
                refreshNewChatDefaults(for: requestedNewChatProvider)
            }
            return
        }
        guard (current.modelProvider == nil ? current.provider : .codex) == provider else { return }
        let option: ModelOption?
        if let activeSessionID {
            option = modelOption(id: current.id, threadID: activeSessionID,
                effort: reasoningSelection.effort?.rawValue, reportedSpeed: speedState.selection)
        } else {
            option = target.configuredModel(id: current.id).model
        }
        if activeSessionID == nil, !keepsNewChatModel(option, visibilityBefore: visibilityBefore) {
            refreshNewChatDefaults(for: current.provider)
        } else if let option, option != current {
            pickerSelection.adoptModel(option)
            refreshReasoningVisibility()
        }
    }

    private func keepsNewChatModel(_ option: ModelOption?, visibilityBefore: ModelVisibility) -> Bool {
        guard let option else { return false }
        let visible = target.modelCatalog.isVisible(option, using: target.modelPickerPreferences.modelVisibility(for: option.modelProvider == nil ? option.provider : .codex))
        switch newChatModelSource {
        case .resolvedDefault: return visible
        case .chosen, .unavailable: return visible || !target.modelCatalog.isVisible(option, using: visibilityBefore)
        }
    }

    func selectDefaultModel(for provider: AgentProvider) {
        guard activeSessionID == nil else { return }
        if let option = target.modelCatalog.defaultModel(for: provider) {
            guard applyModel(option, for: nil, source: .providerDefault) else { return }
        } else {
            pickerSelection.clearModel()
        }
        newChatModelSource = .resolvedDefault(provider)
    }

    @discardableResult
    func adoptNewChatSettings(modelID: String, reasoning: ReasoningSelection,
                              speedState: ConversationSpeedState) -> Bool {
        adoptSettings(modelID: modelID, reasoning: reasoning, speedState: speedState, source: .movedDraft)
    }

    private func adoptSettings(modelID: String, reasoning: ReasoningSelection,
                               speedState: ConversationSpeedState, source: SettingsChangeSource) -> Bool {
        guard target.acceptsWork, activeSessionID == nil else { return false }
        let lookup = target.configuredModel(id: modelID)
        guard let option = lookup.model else {
            pickerSelection.choose(model: nil, reasoning: reasoning, fastMode: speedState)
            newChatModelSource = .unavailable(modelID: modelID, lookup: lookup)
            return false
        }
        applyPickerSettings(model: option, reasoning: visibleReasoning(reasoning, for: option), speedState: speedState,
                            threadID: nil, source: source)
        newChatModelSource = .chosen
        return true
    }

    func selectModel(_ option: ModelOption, for threadID: String?) {
        guard applyModel(option, for: threadID, source: .picker) else { return }
        if threadID == nil { newChatModelSource = .chosen }
        NewChatDefaults.recordModelSelection(option.id, defaults: target.chatDefaults)
    }

    private func applyModel(_ option: ModelOption, for threadID: String?, source: SettingsChangeSource) -> Bool {
        guard let current = pickerSettings(for: threadID), acceptsProvider(option.provider, threadID: threadID) else { return false }
        let reasoning = visibleReasoning(pickerSelection.rememberedReasoning(for: option) ?? current.reasoning, for: option)
        applyPickerSettings(model: option, reasoning: reasoning,
            speedState: current.speedState.changingModel(from: current.model, to: option),
            threadID: threadID, source: source)
        return true
    }

    private func acceptsProvider(_ provider: AgentProvider, threadID: String?) -> Bool {
        if let threadID, let header = target.switchDirectory.header(for: threadID) {
            return header.allowsSwitching || header.selection.provider == provider
        }
        guard let source = threadID ?? draftForkPoint?.threadID, target.switchedConversation(threadID: source) == nil else { return true }
        return AgentProvider.provider(forThreadID: source) == provider
    }

    func selectReasoning(_ selection: ReasoningSelection, for threadID: String?) {
        guard let current = pickerSettings(for: threadID), let model = current.model,
              visibleReasoning(selection, for: model) == selection else { return }
        pickerSelection.remember(selection, for: model)
        NewChatDefaults.recordReasoningSelection(selection, defaults: target.chatDefaults)
        applyPickerSettings(model: model, reasoning: selection,
            speedState: current.speedState, threadID: threadID, source: .picker)
    }

    func selectSpeed(_ speed: ConversationSpeed, for threadID: String?) {
        guard let current = pickerSettings(for: threadID), let model = current.model,
              model.supportsSpeed(speed) else { return }
        NewChatDefaults.recordSpeed(speed, defaults: target.chatDefaults)
        applyPickerSettings(model: model, reasoning: current.reasoning,
            speedState: current.speedState.choosing(speed), threadID: threadID, source: .picker)
    }

    private func visibleReasoning(_ selection: ReasoningSelection, for model: ModelOption) -> ReasoningSelection {
        target.modelPickerPreferences.clamped(selection, for: model)
    }

    func refreshReasoningVisibility() {
        guard target.acceptsWork else { return }
        if let selectedModel, activeSessionID == nil || areConversationSettingsReady {
            let selection = visibleReasoning(reasoningSelection, for: selectedModel)
            if selection != reasoningSelection {
                applyPickerSettings(model: selectedModel, reasoning: selection, speedState: speedState,
                                    threadID: activeSessionID, source: .reasoningVisibility)
            }
        }
        if let voice = voiceConversationSettings, voice.threadId != activeSessionID,
           let model = modelOption(id: voice.model, threadID: voice.threadId, effort: voice.effort, reportedSpeed: voice.speedState.selection) {
            let selection = visibleReasoning(voice.reasoningSelection, for: model)
            if selection != voice.reasoningSelection {
                applyPickerSettings(model: model, reasoning: selection, speedState: voice.speedState,
                                    threadID: voice.threadId, source: .reasoningVisibility)
            }
        }
    }

    private func pickerSettings(for threadID: String?)
        -> (model: ModelOption?, reasoning: ReasoningSelection, speedState: ConversationSpeedState)? {
        guard target.acceptsWork else { return nil }
        if threadID == activeSessionID {
            guard threadID == nil || areConversationSettingsReady else { return nil }
            return (selectedModel, reasoningSelection, speedState)
        }
        guard let settings = voiceConversationSettings, settings.threadId == threadID,
              let model = modelOption(id: settings.model, threadID: settings.threadId, effort: settings.effort,
                                      reportedSpeed: settings.speedState.selection) else { return nil }
        return (model, settings.reasoningSelection, settings.speedState)
    }

    private enum SettingsChangeSource: String {
        case picker = "Manual picker selection"
        case providerDefault = "Provider default selection"
        case movedDraft = "Moved draft selection"
        case draftSetup = "Unsent draft setup"
        case reasoningVisibility = "Reasoning visibility clamp"
    }

    private func applyPickerSettings(model: ModelOption, reasoning: ReasoningSelection,
                                     speedState: ConversationSpeedState, threadID: String?,
                                     source: SettingsChangeSource) {
        logger.notice("\(source.rawValue) thread=\(threadID ?? "new-chat") model=\(model.id) reasoning=\(reasoning.id) speed=\(speedState.selection?.rawValue ?? "unknown")")
        if let threadID, let header = target.switchDirectory.header(for: threadID) {
            saveConversationSelection(model: model, reasoning: reasoning, speedState: speedState, header: header)
        } else if let threadID {
            applyConversationSettings(ConversationSettingsUpdate(threadID: threadID, model: model,
                reasoning: reasoning, speedState: speedState))
        } else {
            pickerSelection.choose(model: model, reasoning: reasoning, fastMode: speedState)
            switch source {
            case .picker, .providerDefault, .movedDraft: chooseNewChatSetup()
            case .draftSetup, .reasoningVisibility: break
            }
        }
    }

    func applySelectedConversationSettings() {
        guard target.acceptsWork, let threadID = activeSessionID,
              let settings = selectedConversationSettings(threadID: threadID) else { return }
        if let header = target.switchDirectory.header(for: threadID), let selectedModel {
            saveConversationSelection(model: selectedModel, reasoning: reasoningSelection, speedState: speedState, header: header)
        } else {
            applyConversationSettings(settings)
        }
    }

    private func selectedConversationSettings(threadID: String) -> ConversationSettingsUpdate? {
        guard let selectedModel else { return nil }
        return ConversationSettingsUpdate(threadID: threadID, model: selectedModel, reasoning: reasoningSelection,
                                          speedState: speedState)
    }

    func settingsNotice(for threadID: String?) -> String? {
        guard let threadID, let turnID = settingsDeferredUntilTurn[threadID],
              target.turns.turn(forThread: threadID)?.turnID == turnID else { return nil }
        return "New settings will be used after the current Claude turn finishes."
    }

    func settingsUpdateError(for threadID: String?) -> String? {
        if threadID == activeSessionID, let message = pickerSelection.unavailableMessage { return message }
        guard let threadID, case .failure(let message) = settingsFeedback[threadID] else { return nil }
        return message
    }

    func isUpdatingSettings(for threadID: String?) -> Bool {
        threadID.map { pendingSettings[$0] != nil } ?? false
    }

    func settingsUpdateWarning(for threadID: String?) -> String? {
        guard let threadID, case .deferred(let message) = settingsFeedback[threadID] else { return nil }
        return message
    }

    var voiceSelectedModel: ModelOption? {
        voiceConversationSettings.flatMap {
            modelOption(id: $0.model, threadID: $0.threadId, effort: $0.effort, reportedSpeed: $0.speedState.selection)
        }
    }

    var voiceConversationSettings: ConversationSettingsUpdate? {
        guard target.realtimeVoice.callOwner == executionTarget,
              let context = target.realtimeVoice.conversationContext,
              let model = modelOption(id: context.model, threadID: context.threadID, effort: context.effort,
                                      reportedSpeed: context.speedState.selection) else { return nil }
        return pendingSettings[context.threadID] ?? ConversationSettingsUpdate(
            threadID: context.threadID, model: model,
            reasoning: context.effort.flatMap(ReasoningEffort.init(rawValue:)).map(ReasoningSelection.effort) ?? .automatic,
            speedState: context.speedState
        )
    }

    private func normalizedConversationSettings(
        _ settings: ConversationSettingsUpdate
    ) -> (settings: ConversationSettingsUpdate, model: ModelOption?) {
        guard let model = modelOption(id: settings.model, threadID: settings.threadId,
                                      effort: settings.effort, reportedSpeed: settings.speedState.selection)
        else { return (settings, nil) }
        return (ConversationSettingsUpdate(threadID: settings.threadId, model: model,
                    reasoning: visibleReasoning(settings.reasoningSelection, for: model),
                    speedState: settings.speedState),
                model)
    }

    private func recordAppliedConversationSettings(_ settings: ConversationSettingsUpdate, currentTurnID: String?,
                                                   warning: String?) async {
        settingsDeferredUntilTurn[settings.threadId] = currentTurnID
        target.realtimeVoice.applyConversationSettings(settings, hostID: hostID)
        settingsFeedback[settings.threadId] = warning.map(SettingsFeedback.deferred)
        await target.metadataService.upsert(
            sessionID: settings.threadId, modelID: settings.model,
            reasoningSelectionID: settings.reasoningSelection.id,
            speed: settings.speedState.remembered,
            source: .selection
        )
    }

    @ObservationIgnored private var pendingSelectionSaves: [String: ConversationSelectionSave] = [:]

    @ObservationIgnored private var pendingSelectionModels: [String: ModelOption] = [:]

    private func saveConversationSelection(model: ModelOption, reasoning: ReasoningSelection,
                                           speedState: ConversationSpeedState, header: ConversationSwitchHeader) {
        guard target.acceptsWork else { return }
        let threadID = header.threadId
        let reasoning = visibleReasoning(reasoning, for: model)
        let settings = ConversationSettingsUpdate(threadID: threadID, model: model, reasoning: reasoning, speedState: speedState)
        let selection = ConversationSwitchHeader.Selection(settings, model: model, replacing: header.selection)
        pendingSettings[threadID] = settings
        pendingSelectionModels[threadID] = model
        pendingSelectionSaves[threadID] = ConversationSelectionSave(threadId: threadID, requestId: UUID().uuidString,
            expectedRevision: pendingSelectionSaves[threadID]?.expectedRevision ?? header.revision, selection: selection)
        if activeSessionID == threadID {
            pickerSelection.chooseForConversation(model: model, reasoning: reasoning, fastMode: speedState)
        }
        settingsFeedback[threadID] = nil
        startSettingsUpdates()
    }

    private func resolveSelectionSave(_ save: ConversationSelectionSave) async throws -> ConversationSelectionSaveResult {
        var delay = Duration.seconds(1)
        for attempt in 1...Self.selectionSaveAttempts {
            do {
                return try await target.gatewayClient.saveConversationSelection(save)
            } catch where attempt < Self.selectionSaveAttempts && Self.leavesSaveUnresolved(error) {
                logger.notice("Retrying selection save thread=\(save.threadId) request=\(save.requestId): \(error.localizedDescription)")
                try await Task.sleep(for: delay)
                guard target.acceptsWork else { throw CancellationError() }
                delay *= 2
            }
        }
        throw CancellationError()
    }

    private static let selectionSaveAttempts = 5

    private static func leavesSaveUnresolved(_ error: any Error) -> Bool {
        if error is URLError { return true }
        return switch error {
        case GatewayClient.ClientError.requestTimedOut, GatewayClient.ClientError.connectionClosed,
             GatewayClient.ClientError.notConnected, GatewayClient.ClientError.gatewayRestarting,
             GatewayClient.ClientError.gatewayNotReady, GatewayClient.ClientError.connectionFailed: true
        default: false
        }
    }

    private func commitSelectionSave(_ save: ConversationSelectionSave, settings: ConversationSettingsUpdate) async throws {
        let threadID = save.threadId
        let result = try await resolveSelectionSave(save)
        guard target.acceptsWork else { return }
        let superseded = pendingSelectionSaves[threadID]?.requestId != save.requestId
        if superseded, result.status == .saved, pendingSelectionSaves[threadID]?.expectedRevision == save.expectedRevision {
            pendingSelectionSaves[threadID]?.expectedRevision = result.conversation.revision
        }
        guard !superseded else {
            target.acceptSwitchHeader(result.conversation, authoritative: true)
            return
        }
        pendingSelectionSaves[threadID] = nil
        pendingSelectionModels[threadID] = nil
        pendingSettings.removeValue(forKey: threadID)
        switch result.status {
        case .saved:
            target.realtimeVoice.applyConversationSettings(settings, hostID: hostID)
        case .conflict:
            settingsFeedback[threadID] = .deferred("This chat’s model was changed elsewhere first.")
        }
        target.acceptSwitchHeader(result.conversation, authoritative: true)
        if let header = target.switchDirectory.header(for: threadID) { adoptSwitchHeader(header) }
    }

    func applyConversationSettings(_ requested: ConversationSettingsUpdate) {
        guard target.acceptsWork else { return }
        let (settings, model) = normalizedConversationSettings(requested)
        pendingSettings[settings.threadId] = settings
        if activeSessionID == settings.threadId, let option = model {
            let reasoning = settings.effort.flatMap(ReasoningEffort.init(rawValue:)).map(ReasoningSelection.effort) ?? .automatic
            pickerSelection.chooseForConversation(model: option, reasoning: reasoning, fastMode: settings.speedState)
        }
        settingsFeedback[settings.threadId] = nil
        startSettingsUpdates()
    }

    private func startSettingsUpdates() {
        guard !ownedTasks.isRunning(.settingsUpdate) else { return }
        ownedTasks.start(.settingsUpdate) { [weak self] in
            guard let self else { return }
            while let (threadID, settings) = pendingSettings.first {
                let feedback = target.feedbackForCurrentConversation()
                do {
                    try Task.checkCancellation()
                    guard target.acceptsWork else { return }
                    if let save = pendingSelectionSaves[threadID] {
                        try await commitSelectionSave(save, settings: settings)
                        continue
                    }
                    let response = try await target.gatewayClient.updateConversationSettings(settings)
                    guard target.acceptsWork else { return }
                    guard pendingSettings[threadID] == settings else { continue }
                    await recordAppliedConversationSettings(settings, currentTurnID: response.currentTurnId,
                                                            warning: response.warning)
                } catch is CancellationError {
                    return
                } catch {
                    guard target.acceptsWork else { return }
                    guard pendingSettings[threadID] == settings else { continue }
                    settingsFeedback[threadID] = .failure("Could not apply \(settings.model) settings: \(error.localizedDescription)")
                    if activeSessionID == threadID { feedback(.error) }
                }
                if pendingSettings[threadID] == settings {
                    pendingSettings.removeValue(forKey: threadID)
                    let refusedSelection = pendingSelectionSaves.removeValue(forKey: threadID) != nil
                    pendingSelectionModels[threadID] = nil
                    if refusedSelection, let header = target.switchDirectory.header(for: threadID) { adoptSwitchHeader(header) }
                }
            }
        }
    }

    /// Entry points that promise a new conversation (the Voice Mode App Intent)
    /// pass `true`. The composer's voice
    /// button passes `false` and must keep the visible conversation.
    func prepareForVoiceModePresentation(
        startsFreshChat: Bool,
        configuration: RemoteCoderVoiceConfiguration? = nil
    ) throws {
        target.cancelConversationWarming()
        guard startsFreshChat else { return }
        let selection = try configuration?.validatedSelection(
            configuredModel: target.configuredModel(id:), defaultModel: target.newChatDefaultModel, preferences: target.modelPickerPreferences)
        startNewConversation()
        guard let selection else { return }
        pickerSelection.adopt(model: selection.model, reasoning: visibleReasoning(selection.reasoning, for: selection.model),
                              fastMode: .selection(selection.speed))
        newChatModelSource = .chosen
    }

    // MARK: - Realtime voice preparation

    func prepareRealtimeVoiceConversation() async throws -> RealtimeVoiceConversationContext {
        try await voicePreparation.prepare()
    }

    func beginVoicePreparation() throws -> RealtimeVoicePreparation.Target {
        guard areConversationSettingsReady else { throw RealtimeVoiceConversationContextError.settingsNotLoaded }
        if let reason = missingClaudeGeminiReason {
            throw RealtimeVoiceConversationContextError.settingsRejected(reason)
        }
        refreshReasoningVisibility()
        let resumableThreadID = activeSessionID
        if resumableThreadID == nil && !messages.isEmpty { startNewConversation() }
        return .init(conversationID: currentConversationID, resumableThreadID: resumableThreadID, draft: currentDraft)
    }

    func captureVoiceStart(resumableThreadID: String?) throws -> RealtimeVoicePreparation.Start {
        guard let model = selectedModel else { throw ModelSelectionError.noModelForVoice }
        let supportsVoice = resumableThreadID.map { target.supports(.voice, threadID: $0) }
            ?? target.supports(.voice, provider: model.provider)
        if !supportsVoice {
            let gated = resumableThreadID.flatMap { target.switchDirectory.header(for: $0)?.allows(.voice) } == false
            throw RealtimeVoiceConversationContextError.settingsRejected(
                gated ? ConversationSwitchHeader.actionUnavailable : "Gemini Voice Mode is unavailable on this host")
        }
        let cwd = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !cwd.isEmpty else { throw AgentProviderError.workingDirectoryRequired(model.provider) }
        return .init(
            model: model, effort: reasoningSelection.effort?.rawValue, serviceTier: serviceTierOverride,
            fastMode: speedState, settingsRevision: settingsSelectionRevision,
            hadPendingSettings: resumableThreadID.flatMap { pendingSettings[$0] } != nil, cwd: cwd,
            history: messages.map {
                RealtimeVoiceHistoryMessage(role: $0.role == .user ? .user : .assistant, text: $0.text, date: $0.date)
            })
    }

    func adoptProvisionalVoiceThread(_ thread: CodexAppServerV2.Thread, conversationID: UUID,
                                     initialConfig: CodexAppServerV2.ThreadStartConfig?) async throws {
        setActiveSessionID(thread.id)
        await target.sessionIndex.record(sessionID: thread.id, conversationID: conversationID)
        await target.conversationList.record(ConversationHeader.prepare(thread))
        if let settings = settingsEstablished(byStarting: thread, with: initialConfig) {
            await recordAppliedConversationSettings(settings, currentTurnID: nil, warning: nil)
        } else {
            applySelectedConversationSettings()
        }
        await ownedTasks.value(.settingsUpdate)
        try Task.checkCancellation()
        if let settingsUpdateError = settingsUpdateError(for: thread.id) {
            throw RealtimeVoiceConversationContextError.settingsRejected(settingsUpdateError)
        }
    }

    private func settingsEstablished(byStarting thread: CodexAppServerV2.Thread,
                                     with initialConfig: CodexAppServerV2.ThreadStartConfig?) -> ConversationSettingsUpdate? {
        guard let initialConfig, target.acceptsWork, activeSessionID == thread.id, pendingSettings[thread.id] == nil,
              let selected = selectedConversationSettings(threadID: thread.id) else { return nil }
        let settings = normalizedConversationSettings(selected).settings
        guard settings.effort == initialConfig.modelReasoningEffort.rawValue,
              settings.matchesThreadSelection(thread) else { return nil }
        return settings
    }

    func present(_ session: ConversationSession) {
        observe(session)
    }

    func refreshRealtimeVoiceConversation(
        _ context: RealtimeVoiceConversationContext, using voiceGateway: GatewayClient
    ) async throws -> RealtimeVoiceConversationContext {
        let settingsRevision = settingsSelectionRevision
        let hadPendingSettings = pendingSettings[context.threadID] != nil
        let priorVoiceSettings = voiceConversationSettings
        let read = try await voicePreparation.refreshedContext(context, using: voiceGateway)
        var refreshed = read.context
        if target.acceptsWork, target.gatewayClient === voiceGateway, target.ownsActiveVoiceCall,
           target.realtimeVoice.conversationContext?.realtimeSessionID == context.realtimeSessionID,
           !hadPendingSettings, pendingSettings[context.threadID] == nil,
           settingsSelectionRevision == settingsRevision, voiceConversationSettings == priorVoiceSettings,
           let extra = read.thread.extra, extra.hasServiceTier {
            refreshed.speedState = refreshed.speedState.reading(extra)
            acceptThreadTierReadback(extra, threadID: context.threadID, selectionRevision: settingsRevision)
            target.realtimeVoice.acceptConversationReadback(threadID: context.threadID,
                realtimeSessionID: context.realtimeSessionID, hostID: hostID)
        }
        return refreshed
    }

    func readIncomingVoiceSettings(_ context: RealtimeVoiceConversationContext,
                                   using voiceGateway: GatewayClient,
                                   ownsCall: @escaping @MainActor () -> Bool,
                                   readThread: @escaping @Sendable (String) async throws -> CodexAppServerV2.ThreadReadResponse)
        async -> VoiceIncomingSettingsRead {
        let settingsRevision = settingsSelectionRevision
        let visibleTargetAtStart = activeSessionID == context.threadID
        let incomingRevision = target.realtimeVoice.incomingSettingsRevision(
            for: context, hostID: hostID)
        let hadPendingSettings = pendingSettings[context.threadID] != nil
        let priorVoiceSettings = voiceConversationSettings
        let ownsRead = {
            !Task.isCancelled && !self.isRetired && self.target.gatewayClient === voiceGateway
                && ownsCall()
        }
        let isCurrent = {
            ownsRead() && !hadPendingSettings && self.pendingSettings[context.threadID] == nil
                && self.voiceConversationSettings == priorVoiceSettings
                && (!visibleTargetAtStart || self.settingsSelectionRevision == settingsRevision)
                && self.target.realtimeVoice.incomingSettingsRevision(
                    for: context, hostID: self.hostID) == incomingRevision
        }
        let rememberedState = await incomingVoiceConversationSpeedState(for: context)
        var updated = context
        updated.speedState = rememberedState
        guard ownsRead() else { return .init(context: context, readModelAndEffort: false, readFastMode: false) }
        guard isCurrent() else { return .init(context: updated, readModelAndEffort: false, readFastMode: false) }
        do {
            let response = try await readThread(context.threadID)
            guard ownsRead() else { return .init(context: context, readModelAndEffort: false, readFastMode: false) }
            guard isCurrent(), response.thread.id == context.threadID else {
                return .init(context: updated, readModelAndEffort: false, readFastMode: false)
            }
            if let reportedModel = response.thread.model {
                updated.model = reportedModel
                updated.effort = response.thread.reasoningEffort?.rawValue
            }
            let reportsTier = response.thread.extra?.hasServiceTier == true
            if let extra = response.thread.extra, reportsTier {
                updated.speedState = updated.speedState.reading(extra)
                acceptThreadTierReadback(extra, threadID: context.threadID, selectionRevision: settingsRevision)
            }
            return .init(context: updated, readModelAndEffort: response.thread.model != nil,
                readFastMode: reportsTier)
        } catch {
            logger.notice("Could not read incoming voice tier thread=\(context.threadID): \(error.localizedDescription)")
            guard ownsRead() else { return .init(context: context, readModelAndEffort: false, readFastMode: false) }
            return .init(context: updated, readModelAndEffort: false, readFastMode: false)
        }
    }

    func incomingVoiceConversationSpeedState(for context: RealtimeVoiceConversationContext) async -> ConversationSpeedState {
        let saved = await target.metadataService.metadata(for: context.threadID)
        guard let saved else {
            return context.speedState
        }
        return context.speedState.restoringPreference(saved.rememberedSpeed)
    }

    func discardProvisionalRealtimeVoiceConversation(threadID: String?) async {
        guard messages.isEmpty,
              let threadID,
              activeSessionID == threadID
        else { return }

        setActiveSessionID(nil)
        activeConversation = nil
        await target.sessionIndex.remove(sessionID: threadID)
        await target.conversationList.forget(threadID)
        logger.info("discarded failed provisional realtime voice thread")
    }

    // MARK: - Questions and focus

    /// Set by a question push tap; the screen reveals the card and clears it.
    private(set) var questionFocusRequest: QuestionFocusRequest?

    func requestQuestionFocus(itemID: String) {
        questionFocusRequest = QuestionFocusRequest(itemID: itemID, token: (questionFocusRequest?.token ?? 0) + 1)
    }

    func clearQuestionFocusRequest() {
        questionFocusRequest = nil
    }

    func questionAddress(itemID: String) -> QuestionAddress? {
        activeSessionID.map { QuestionAddress(conversation: .init(hostID: hostID, threadID: $0), itemID: itemID) }
    }

    func questionPrompt(for address: QuestionAddress) -> QuestionPrompt? {
        guard target.acceptsWork, address.conversation.target == executionTarget, address.conversation.threadID == activeSessionID else { return nil }
        return questionPrompts[address.itemID]
    }

    func questionEditor(for address: QuestionAddress, prompt: QuestionPrompt) -> QuestionEditor {
        target.questions.editor(for: address, prompt: prompt, activeThreadID: activeSessionID) { [weak self] address, entries, version in
            guard let self else { throw CancellationError() }
            return try await self.answerQuestion(address, entries: entries, version: version)
        }
    }

    func refreshQuestion(_ address: QuestionAddress) async {
        await target.questions.refresh(address)
    }

    /// Answers one model question card. The envelope is what the agent receives;
    /// the answers alone are what the transcript shows. It steers the running
    /// turn or starts a new one exactly like a typed message.
    func answerQuestion(_ address: QuestionAddress, entries: [QuestionReplyEnvelope.Entry], version: QuestionVersion) async throws -> UUID {
        let feedback = target.feedbackForCurrentConversation()
        do { return try await submitQuestion(address, entries: entries, version: version) }
        catch {
            if !(error is CancellationError) { feedback(.error) }
            throw error
        }
    }

    private func submitQuestion(_ address: QuestionAddress, entries: [QuestionReplyEnvelope.Entry], version: QuestionVersion) async throws -> UUID {
        guard address.conversation.hostID == hostID, address.conversation.threadID == activeSessionID,
              entries.allSatisfy({ $0.itemID == address.itemID }), !entries.isEmpty,
              questionPrompts[address.itemID]?.version == version
        else { throw ConversationState.QuestionSubmissionError.stale }
        if !canSteerCurrentConversation && !isCurrentConversationBusy,
           let message = idleQuestionSubmissionBlock?() {
            throw AccountServiceError.rejected(message)
        }
        guard target.acceptsWork, areConversationSettingsReady, let draft = currentDraft else { throw ConversationState.QuestionSubmissionError.notReady }
        if let block = currentConversationDispatchBlock { throw block }
        let resolved = ResolvedDispatchMessage(content: .questionReply(entries), fileAttachments: [])
        return try await dispatch(resolved, draft: draft, interactionMode: .text, expectedQuestionVersion: version)
    }

    func visualID(titled title: String) -> VisualID? {
        openAddress.map { VisualID(conversation: $0, title: title) }
    }

    func openVisual(_ row: VisualRow, from source: String?) {
        guard let visual = visualID(titled: row.title),
              visuals.visual(titled: row.title)?.versions.contains(row.version) == true else { return }
        viewer.open(row, visual: visual, source: source)
        viewerCoverChanged()
    }

    func openLatestVisual(titled title: String, from source: String) {
        guard let visual = visuals.visual(titled: title) else { return }
        openVisual(VisualRow(title: visual.title, turnID: nil, version: visual.latest, placement: .latest), from: source)
    }

    func closeVisual() {
        guard viewer.presented != nil else { return }
        viewer.close()
        viewerCoverChanged()
    }

    func openVisual(_ context: VisualContext) {
        guard let visual = visuals.visual(titled: context.title) else { return }
        let version = visual.versions.last { $0.reference.digest == context.version } ?? visual.latest
        openVisual(VisualRow(title: visual.title, turnID: nil, version: version,
            placement: visual.latest == version ? .latest : .earlier), from: nil)
    }

    private struct VisualContextCapture {
        let address: ConversationAddress
        let open: (VisualID, VisualVersion)?
        let sent: (VisualID, VisualVersion)?
        let fixing: (VisualID, VisualVersion)?
        let pins: [VisualPin]
        let catalog: VisualCatalog
    }

    private func captureVisualContext(pins: [VisualPin], source: (VisualID, VisualVersion)? = nil,
                                      fixing: Bool = false) -> VisualContextCapture? {
        guard let address = openAddress, target.supportsVisualState else { return nil }
        let catalog = visuals
        let open = viewer.resolve(in: catalog).map { selection in
            (VisualID(conversation: address, title: selection.visual.title), selection.version)
        }
        return VisualContextCapture(address: address, open: open, sent: fixing ? nil : source,
                                    fixing: fixing ? source : nil, pins: pins, catalog: catalog)
    }

    private func visualContexts(from capture: VisualContextCapture?) async -> VisualTouches.Batch {
        guard let capture else { return VisualTouches.Batch(contexts: []) }
        let recorded = touches.capture(for: capture.address)
        for registration in recorded.registrations { _ = await registration.result }
        await target.visualStates.flush(capture.address)
        let known = await target.visualStates.known(in: capture.address)
        return touches.contexts(for: recorded, open: capture.open, sent: capture.sent, fixing: capture.fixing,
                                pins: capture.pins, catalog: capture.catalog, known: known)
    }

    func sendFromVisual(_ text: String, visual: VisualID, version: VisualVersion, fixing: Bool = false) async throws {
        let feedback = target.feedbackForCurrentConversation()
        do {
            guard visual.conversation == openAddress, acceptsConversationInput else { throw VisualStateError.unavailable }
            guard target.acceptsWork, areConversationSettingsReady, let draft = currentDraft else {
                throw ConversationState.QuestionSubmissionError.notReady
            }
            if let block = currentConversationDispatchBlock { throw block }
            if !fixing { guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               text.utf8.count <= InlinePastedText.maximumPageSendBytes else { throw VisualStateError.unavailable } }
            try await dispatch(ResolvedDispatchMessage(content: .visualText(text), fileAttachments: []),
                               draft: draft, interactionMode: .text, visualSource: (visual, version), fixing: fixing)
        } catch {
            if !(error is CancellationError) { feedback(.refused) }
            throw error
        }
    }

    func pageChannel(for visual: VisualID, version: VisualVersion, surface: VisualStateStore.SurfaceID,
                     report: @escaping @MainActor (VisualPageReport) -> Void) -> VisualPageChannel {
        let states = target.visualStates
        let gateway = target.gatewayClient
        return VisualPageChannel(
            send: { [weak self] text in
                guard let self else { throw VisualStateError.unavailable }
                try await sendFromVisual(text, visual: visual, version: version)
            },
            load: { [weak self] in
                guard let self, openAddress == visual.conversation, target.supportsVisualState else { throw VisualStateError.unavailable }
                return try await states.load(visual).json
            },
            save: { [weak self] json in
                guard let self, openAddress == visual.conversation, target.supportsVisualState else {
                    return Task { throw VisualStateError.unavailable }
                }
                let previous = touches.registration(for: visual)
                let registration = Task {
                    _ = await previous?.result
                    return try await states.stageSave(json, for: visual, from: surface)
                }
                touches.recordSave(visual, version: version, registration: registration)
                return Task { _ = try await registration.value.value() }
            },
            run: { [weak self] command in
                guard let self else { throw VisualStateError.unavailable }
                let cwd = try directory(for: command, in: visual)
                let started = ContinuousClock.now
                let logger = AppLogger(category: "Visual")
                let identity = "title=\(visual.title) version=\(version.reference.digest) program=\(command.argv.first ?? "")"
                do {
                    let result = try await gateway.execCommand(command.argv, cwd: cwd,
                        timeout: min(command.timeout ?? .seconds(120), .seconds(120)))
                    logger.notice("run \(identity) exit=\(result.exitCode) duration=\(String(describing: started.duration(to: .now)))")
                    return VisualCommandResult(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr)
                } catch {
                    logger.notice("run \(identity) exit=unknown duration=\(String(describing: started.duration(to: .now)))")
                    throw error
                }
            },
            commands: VisualLiveCommands { [weak self] command in
                guard let self else { throw VisualStateError.unavailable }
                let request = LiveCommandRequest(command: command.argv, cwd: try directory(for: command, in: visual),
                    timeoutMs: command.timeout.map { max(1, Int($0 / .milliseconds(1))) })
                let identity = "title=\(visual.title) version=\(version.reference.digest) program=\(command.argv.first ?? "")"
                return LiveCommand(connect: { try await gateway.openLiveCommand(request) }) { end in
                    AppLogger(category: "Visual").notice("live run \(identity) exit=\(end.exitCode.map(String.init) ?? "stopped") duration=\(String(describing: end.duration))")
                }
            },
            report: { [weak self] event in
                if case .error(let message) = event { self?.touches.recordError(message, on: visual, version: version) }
                report(event)
            })
    }

    private func directory(for command: VisualCommand, in visual: VisualID) throws -> String {
        guard openAddress == visual.conversation else { throw VisualStateError.unavailable }
        if let path = command.cwd, path.hasPrefix("/") { return path }
        guard let folder = visualCommandDirectory else {
            throw VisualStateError.refused("The conversation has no working directory.")
        }
        return command.cwd.map { URL(filePath: $0, relativeTo: URL(filePath: folder, directoryHint: .isDirectory)).standardizedFileURL.path }
            ?? folder
    }

    private var visualCommandDirectory: String? {
        guard let activeConversation else { return workingDirectory }
        guard activeConversation.id == openThreadID, !activeConversation.cwd.isEmpty else { return nil }
        return activeConversation.cwd
    }

    func addVisualPin(to visual: VisualID, version: VisualVersion, label: String, selector: String) {
        guard visual.conversation == openAddress, acceptsConversationInput else { return }
        let digest = version.reference.digest
        var attachments = composerAttachments.filter { attachment in
            guard let pin = attachment.visualPin, pin.title.utf8.elementsEqual(visual.title.utf8) else { return true }
            return pin.version == digest
        }
        guard attachments.filter({ $0.visualPin?.title.utf8.elementsEqual(visual.title.utf8) == true }).count
                < VisualContext.maximumPins else {
            target.feedbackForCurrentConversation()(.refused)
            return
        }
        attachments.append(ComposerAttachment(id: UUID(), content: .visualPin(
            VisualPin(title: visual.title, version: digest, label: String(label.unicodeScalars.prefix(80)), selector: selector))))
        composerAttachments = attachments
        target.feedbackForCurrentConversation()(.selection)
    }

}

extension ChatScreenModel {
    var isRetired: Bool { target.isRetired }
    var hostID: UUID { target.hostID }
    var executionTarget: ExecutionTarget { target.target }
    var openThreadID: String? { activeSessionID ?? activeConversation?.id }

    var openAddress: ConversationAddress? {
        openThreadID.map { ConversationAddress(hostID: hostID, threadID: $0) }
    }
}

private struct SeenCompletion: Equatable {
    let threadID: String
    let completedAt: Int64
}
