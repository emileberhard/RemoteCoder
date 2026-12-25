import Foundation
import Observation
import OSLog
import PhotosUI
import SpeechKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class ChatTargetModel: GatewayEventSink, TranscriptRecoverySource, ConversationWarmingHost, TurnDispatchHost,
    VoiceCallHost, DictationHost {
    @ObservationIgnored private var registeredScreens: [WeakScreen] = []
    private struct WeakScreen { weak var screen: ChatScreenModel? }
    static let presentingScreenCapacity = 8
    private static let routeMoveInterval = Duration.seconds(30)
    private static let deferredRouteMoveDelay = Duration.seconds(1)
    private static let warmingDwell = Duration.seconds(1)
    @ObservationIgnored lazy var conversationWarmer = ConversationWarmer(host: self, conversations: conversations, history: historyService)
    @ObservationIgnored var recentConversations = RecentConversationCache(capacity: 8)
    @ObservationIgnored private var warmingRequested = false
    #if os(macOS) && RC_PERF_HARNESS
    @ObservationIgnored var switchFixtures: [String: SwitchFixture] = [:]
    #endif
    @ObservationIgnored private var activityReadRequested = false

    @ObservationIgnored private let logger = AppLogger(category: "CodexChat")
    @ObservationIgnored private let browserDictationRole: BrowserDictationRole?

    @ObservationIgnored private let debugLogger = Logger(subsystem: AppLogger.subsystem, category: "CodexChat")

    /// The one gateway host this model speaks to for its whole lifetime.
    ///
    /// Every runtime dictionary here is keyed by thread/turn id, which is only
    /// unique within a host; rebinding a live model to another address is what
    /// made turns, resumes and recovery cross machines.
    @ObservationIgnored let host: GatewayHostConfiguration
    @ObservationIgnored let hostServices: HostServices
    let fileOpener: HostFileOpener
    var target: ExecutionTarget { ExecutionTarget(hostID: hostID) }
    var hostID: UUID { host.id }
    var dispatchModelCatalog: CodexModelCatalog? { codexModels.catalog }
    /// Follows a settings rename without retiring the connection.
    private(set) var hostDisplayName: String

    @ObservationIgnored let sessionIndex: ConversationIndex
    @ObservationIgnored private let gateway: GatewayClient
    @ObservationIgnored private(set) lazy var visualStates = VisualStateStore(
        read: { [gateway] in try await gateway.readVisualState($0) },
        write: { [gateway] in try await gateway.writeVisualState($0, json: $1) })
    var supportsVisualState: Bool { directories.information?.visualState == true }
    @ObservationIgnored let turnStops: TurnStops
    @ObservationIgnored lazy var dispatcher = TurnDispatcher(
        host: self, gateway: gateway, turns: turns, stops: turnStops, conversations: conversations,
        sessionIndex: sessionIndex, metadata: metadataService, drafts: drafts)
    @ObservationIgnored let historyService: GatewayHistoryService
    @ObservationIgnored let metadataService: ConversationMetadataService
    private(set) var metadataStatus = SessionMetadataStatus()
    var gatewayWarning: GatewayWarning?
    private(set) var providerHealth: ProviderHealth?
    private(set) var antigravityStatus: AntigravityStatus?
    private(set) var quotaRefreshError: String?
    private(set) var isResolvingMetadata = false

    @ObservationIgnored let voiceHistoryStore: RealtimeVoiceHistoryStore
    @ObservationIgnored let directories: HostDirectories
    @ObservationIgnored private let directoryVisibilityOwner = UUID()

    @ObservationIgnored private var lifecycle = TargetLifecycle()
    /// The workspace shows one model at a time; hidden models keep working but
    /// must not publish device-wide state such as the foreground session marker.
    var isVisible: Bool { lifecycle.presentation.presented && !lifecycle.isRetired }
    @ObservationIgnored private var feedbackVisibilityGeneration = 0
    @ObservationIgnored private let haptics: HapticService
    /// A removed or reconfigured host retires its model; late async work must
    /// not restart polling or publish into its replacement.
    var isRetired: Bool { lifecycle.isRetired }
    var acceptsWork: Bool { lifecycle.acceptsWork }
    @ObservationIgnored private var terminationTask: Task<[String], Never>?
    @ObservationIgnored private(set) var pendingTerminationOperation: String?
    @ObservationIgnored private var retirementTask: Task<Void, Never>?
    @ObservationIgnored private let preparation = TargetPreparation()
    @ObservationIgnored private var routeMoveLoop: Task<Void, Never>?
    @ObservationIgnored private var routeMoveRunning = false
    @ObservationIgnored private var routeMoveRequested = false
    var isPrepared: Bool {
        #if os(macOS) && RC_PERF_HARNESS
        if PerfBuild.isDisabled("lifetimePreparation") { return false }
        #endif
        return preparation.isPrepared
    }
    private enum OwnedTask: Hashable {
        #if os(macOS) && RC_PERF_HARNESS
        case preparation
        #endif
        case launchOpening, lifecycle, metadataStatus, metadataAction, inventoryRefresh, scheduledActivityRead
        case conversationActivity, historyAutoRefresh, historyInvalidation(String), warmConversations
        case routeMove, codexModelCacheLoad, codexModelRefresh, takeOver, marksSync, historyHeaderRecovery, historyRetry
        case titleRegeneration(String), titleRename(String), createdThreadHistory(String), switchHeaderRead(String)
    }
    /// Turn dispatch is unstructured on purpose — a send must outlive the view
    /// that started it — so the model owns the handles and cancels them when its
    /// host is removed or reconfigured.
    @ObservationIgnored private let ownedTasks = OwnedTasks<OwnedTask>()
    @ObservationIgnored private(set) var launchReadThreadID: String?
    /// Supersedes pending workspace navigation when another conversation opens.
    @ObservationIgnored var onConversationNavigation: (@MainActor () -> Void)?
    @ObservationIgnored var onGatewayReconnect: (@MainActor () -> Void)?
    @ObservationIgnored var onLiveActivityHint: (@MainActor () -> Void)?
    @ObservationIgnored private var hasConnectedGateway = false
    /// Set by the workspace to retire a banner when its conversation is opened.
    @ObservationIgnored var onActiveSessionChange: (@MainActor (ChatTargetModel) -> Void)?

    let turns = TurnRegistry()
    @ObservationIgnored let switchDirectory = ConversationSwitchDirectory()

    @ObservationIgnored private lazy var eventPump = GatewayEventPump(gateway: gateway, conversations: conversations, sink: self)
    @ObservationIgnored private var scheduledActivityDue: ContinuousClock.Instant?
    @ObservationIgnored private var activitySnapshotVersion: (epoch: String, revision: UInt64)?
    @ObservationIgnored private var activityReadFailures = 0
    private var isInBackground: Bool { lifecycle.isBackgrounded }
    private var isSceneActive: Bool { lifecycle.isSceneLive }
    var isSceneLive: Bool { lifecycle.isSceneLive }
    private var isVoiceModeActive: Bool { lifecycle.voiceCallActive }
    @ObservationIgnored private let backgroundExecution: any BackgroundExecution
    @ObservationIgnored let chatDefaults: UserDefaults
    let drafts: ComposerDraftStore
    let fileImports: FileAttachmentImports

    var activeSessionID: String? { primaryScreen?.activeSessionID }
    var historyBusySessionIDs: Set<String> { turns.busyThreadIDs }

    var historyActivityStates: [String: CodexGatewayDaemon.ActivityState] {
        let managed = historyBusySessionIDs
        let threads = conversationList.threads
        var states = [String: CodexGatewayDaemon.ActivityState](minimumCapacity: threads.count + managed.count)
        for thread in threads {
            states[thread.id] = conversationActivity.state(for: thread.id, hasManagedTurn: managed.contains(thread.id))
        }
        for id in managed where states[id] == nil {
            states[id] = conversationActivity.state(for: id, hasManagedTurn: true)
        }
        return states
    }

    var activityLookup: @Sendable (String) -> CodexGatewayDaemon.ActivityState? {
        let activity = conversationActivity
        let managed = historyBusySessionIDs
        return { activity.state(for: $0, hasManagedTurn: managed.contains($0)) }
    }

    func historyActivityState(of threadID: String) -> CodexGatewayDaemon.ActivityState {
        conversationActivity.state(for: threadID, hasManagedTurn: historyBusySessionIDs.contains(threadID))
    }

    var conversationActivity = ConversationActivity()

    private func markActivityUnavailable() {
        conversationActivity = ConversationActivity()
        turns.clearAllMissing()
    }

    func dismissStopFailure() {
        turnStops.dismissFailure()
    }

    struct ConversationTakeOver: Equatable {
        let threadID: String
        var failure: String?
    }

    private(set) var takeOver: ConversationTakeOver?

    func takeOverConversation(threadID: String) {
        guard acceptsWork, takeOver == nil || takeOver?.failure != nil else { return }
        let feedback = feedbackForCurrentConversation()
        takeOver = ConversationTakeOver(threadID: threadID)
        logger.notice("take over requested thread=\(threadID)")
        ownedTasks.start(.takeOver) { [weak self] in
            guard let self else { return }
            do {
                try await self.gateway.takeOverConversation(threadID: threadID)
                try Task.checkCancellation()
                await self.fetchActiveTurnsOnce()
                self.takeOver = nil
                feedback(.success)
            } catch is CancellationError {
                self.takeOver = nil
            } catch {
                self.logger.error("take over failed thread=\(threadID) error=\(error.localizedDescription)")
                self.takeOver = ConversationTakeOver(threadID: threadID, failure: error.localizedDescription)
                feedback(.error)
            }
        }
    }

    func renameThread(threadID: String, name: String, onFailure: @escaping @MainActor (String) -> Void) {
        guard acceptsWork else { return }
        ownedTasks.start(.titleRename(threadID)) { [weak self] in
            guard let self else { return }
            do {
                try await self.gateway.renameThread(threadID: threadID, name: name)
                self.haptics.play(.success)
            } catch is CancellationError {
            } catch {
                self.logger.error("rename failed thread=\(threadID) error=\(error.localizedDescription)")
                self.haptics.play(.error)
                onFailure(error.localizedDescription)
            }
        }
    }

    func regenerateTitle(threadID: String, onFailure: @escaping @MainActor (String) -> Void) {
        guard acceptsWork, !ownedTasks.isRunning(.titleRegeneration(threadID)) else { return }
        logger.notice("title regeneration requested thread=\(threadID)")
        ownedTasks.start(.titleRegeneration(threadID)) { [weak self] in
            guard let self else { return }
            do {
                try await self.gateway.regenerateTitle(threadID: threadID)
                self.haptics.play(.success)
            } catch is CancellationError {
            } catch {
                self.logger.error("title regeneration failed thread=\(threadID) error=\(error.localizedDescription)")
                self.haptics.play(.error)
                onFailure(error.localizedDescription)
            }
        }
    }

    func dismissTakeOverFailure() {
        if takeOver?.failure != nil { takeOver = nil }
    }

    func turnsChanged(_ change: TurnRegistryChange) {
        requestAddedQuestionScopes()
        turnStops.retain(running: turns.runningTurns)
        if change.countBefore != change.countAfter {
            logger.notice(
                "active tasks changed old=\(change.countBefore) new=\(change.countAfter) summary=\(self.liveActivityDebugSummary())"
            )
        }
        if change.countAfter < change.countBefore { scheduleRouteMove() }
        if change.countBefore != change.countAfter { onLiveActivityHint?() }
        run(lifecycle.handle(.activeWorkChanged(count: turns.liveActivityTaskCount)))
    }

    var questionAskTimesByThreadID: [String: [Int64]] {
        questions.pendingAskTimesByThreadID.keys.reduce(into: [:]) { times, threadID in
            times[threadID] = questionAskTimes(of: threadID)
        }
    }
    func questionAskTimes(of threadID: String) -> [Int64] {
        let marks = conversationList.marks
        return (questions.pendingAskTimesByThreadID[threadID] ?? [])
            .filter { marks.isUnseenQuestion(askedAtMs: $0, in: threadID) }.map { $0 / 1000 }
    }
    func waitingSinceByThreadID(in states: [String: CodexGatewayDaemon.ActivityState]) -> [String: Int64] {
        states.reduce(into: [:]) { times, entry in
            if entry.value == .waiting, let since = conversationActivity.waitingSince(for: entry.key) { times[entry.key] = since }
        }
    }
    func waitingSince(of threadID: String) -> Int64? {
        historyActivityState(of: threadID) == .waiting ? conversationActivity.waitingSince(for: threadID) : nil
    }
    var newestRequestTimesByThreadID: [String: Int64] {
        questionAskTimesByThreadID.compactMapValues { $0.max() }
            .merging(waitingSinceByThreadID(in: historyActivityStates), uniquingKeysWith: max)
    }
    @ObservationIgnored lazy var questions = QuestionReplica(
        hostID: hostID, remote: gateway, sessions: conversations,
        asksQuestions: { [weak self] threadID in
            self?.switchedConversation(threadID: threadID) != nil || AgentProvider.provider(forThreadID: threadID).asksAsyncQuestions
        },
        presentedPrompt: { [weak self] address in self?.screens.lazy.compactMap { $0.questionPrompt(for: address) }.first })

    /// Off-main pre-parsed presentation per message; bubbles only display.
    let renderedMessages = RenderedMessageStore()
    @ObservationIgnored let conversations: ConversationSessions
    let observation: ConversationObservationCoordinator
    @ObservationIgnored private var activityRevision: UInt64 = 0

    private var isHistoryDrawerOpen: Bool { lifecycle.presentation.drawerOpen }
    let codexModels: CodexModelCatalogService
    @ObservationIgnored let modelCatalog: TargetModelCatalog
    let modelPickerPreferences: ModelPickerPreferences
    var codexModelVisibility: ModelVisibility { modelPickerPreferences.codexModelVisibility }

    var voice: VoiceInputController
    var voiceError: String?
    @ObservationIgnored let realtimeVoice: VoiceCall
    @ObservationIgnored let gatewayPolicy: SharedGatewayPolicy

    let availability: HostAvailabilityTracker
    var gatewayRoute: GatewayRoute.Kind? { availability.current.route }
    var isGatewayConnected: Bool { gatewayRoute != nil }

    var presentation: HostPresentation {
        HostPresentation(availability.current, historyFailure: conversationList.readFailure,
                         context: .current(hostName: hostDisplayName, device: ThisDevice.noun))
    }

    @ObservationIgnored private lazy var transcriptRecovery = TranscriptRecovery(source: self)

    var remoteHomePath: String? { directories.lastKnownHomePath }

    var favoriteFolderHost: FavoriteFolder.Host {
        FavoriteFolder.Host(id: hostID, name: hostDisplayName, paths: directories.favorites, remoteHomePath: remoteHomePath)
    }

    var favoriteFolders: [FavoriteFolder] { FavoriteFolder.list([favoriteFolderHost]) }

    var conversationList: ConversationList

    func modelOptions(for provider: AgentProvider) -> [ModelOption] {
        modelCatalog.options(for: provider)
    }
    func newChatDefaultModel() -> NewChatModelLookup {
        modelCatalog.newChatDefault(for: nil, health: providerHealth)
    }
    func configuredModel(id: String) -> NewChatModelLookup {
        modelCatalog.configured(id: id)
    }

    private func refreshQuestionScopes() {
        guard let scopes = questionScopeThreads() else { return }
        questions.requestScopes(scopes)
    }

    private func requestAddedQuestionScopes() {
        guard let scopes = questionScopeThreads() else { return }
        questions.requestAddedScopes(scopes)
    }

    private func questionScopeThreads() -> Set<String>? {
        guard acceptsWork, !isInBackground else { return nil }
        var threads = Array(turns.trackedThreadIDs.sorted().prefix(12))
        if isHistoryDrawerOpen { threads += conversationList.threads.prefix(16).map(\.id) }
        let scoped = Set(threads).union(shownThreadIDs)
        #if os(macOS) && RC_PERF_HARNESS
        return scoped.subtracting(switchFixtures.keys)
        #else
        return scoped
        #endif
    }

    func gatewayQuestionsChanged(_ change: ServerNotification.QuestionsChanged) {
        let threadID = change.threadID
        guard acceptsWork,
              isShown(threadID) || turns.turn(forThread: threadID) != nil ||
                isHistoryDrawerOpen && conversationList.threads.prefix(16).contains(where: { $0.id == threadID }) else { return }
        questions.changed(change)
    }

    func agents(threadID: String) -> ConversationAgentsModel? {
        guard supports(.agents, threadID: threadID) else { return nil }
        let agents = agentsModel(threadID: threadID)
        recentConversations.record(agents)
        return agents
    }

    @ObservationIgnored var agentHosts: @MainActor () -> [ConversationAgentsHost] = { [] }
    @ObservationIgnored var agentCoverage: @MainActor () -> [ClusterCoverage] = { [] }
    @ObservationIgnored var linkedAutomationCount: @MainActor (String) -> Int = { _ in 0 }

    func agentPlacementChanged() {
        let visible = isOnScreen ? Set(presentingScreens.compactMap { $0.conversationAgents?.id }) : []
        var updated: Set<UUID> = []
        for screen in screens {
            guard let agents = screen.conversationAgents, updated.insert(agents.id).inserted else { continue }
            if visible.contains(agents.id) { agents.refreshAfterPlacement() }
            else { agents.invalidate() }
        }
    }

    private func agentsModel(threadID: String) -> ConversationAgentsModel {
        let model = screens.lazy.compactMap(\.conversationAgents).first { $0.threadID == threadID }
            ?? recentConversations.agents(threadID: threadID)
            ?? ConversationAgentsModel(address: ConversationAddress(hostID: hostID, threadID: threadID),
                                       gateway: gateway)
        model.clusterHosts = { [weak self] in self?.agentHosts() ?? [] }
        model.knownCoverage = { [weak self] in self?.agentCoverage() ?? [] }
        return model
    }

    private var isOnScreen: Bool { lifecycle.isOnScreen }

    private func reconcileObservation() {
        for screen in screens { screen.publishSeenCompletion() }
        var desired: [String: ConversationSession] = [:]
        if isOnScreen {
            for screen in presentingScreens.prefix(Self.presentingScreenCapacity) {
                guard let thread = screen.activeSessionID,
                      !switchDirectory.replaysFromGatewayHistory(threadID: thread),
                      let session = screen.selectedConversation else { continue }
                desired[thread] = session
            }
        }
        observation.observe(desired)
    }

    private func synchronizeHeaderProtection() {
        let protected = conversationActivity.knownActiveThreadIDs.union(historyBusySessionIDs)
            .union(screens.compactMap(\.activeSessionID))
            .union(screens.compactMap { screen in
                guard let conversation = screen.activeConversation, conversation.id == screen.activeSessionID,
                      let parent = conversation.agentParentAddress(localHostID: hostID), parent.hostID == hostID else { return nil }
                return parent.threadID
            })
            .union(questionAskTimesByThreadID.compactMap { $0.value.isEmpty ? nil : $0.key })
        if conversationList.setProtectedThreadIDs(protected), !isRetired, !ownedTasks.isRunning(.historyHeaderRecovery) {
            ownedTasks.start(.historyHeaderRecovery) { [weak self] in await self?.conversationList.recoverProtectedHeaders(now: .now) }
        }
    }

    func synchronizeConversationActivity() {
        synchronizeHeaderProtection()
        activityRevision += 1
        guard !ownedTasks.isRunning(.conversationActivity) else { return }
        ownedTasks.start(.conversationActivity) { [weak self] in
            guard let self else { return }
            var applied: UInt64 = 0
            while applied != self.activityRevision, self.acceptsWork, !Task.isCancelled {
                applied = self.activityRevision
                let active = self.turns.runningTurns
                await self.conversations.synchronizeActivity(active)
            }
        }
    }

    @ObservationIgnored var gatewayClient: GatewayClient { gateway }

    /// Previews and tests that do not care which host they talk to.
    convenience init(chatDefaults: UserDefaults = AppStorageScope.current.defaults,
                     modelPickerPreferences: ModelPickerPreferences, syncedPreferences: SyncedPreferenceStore, voiceCalls: VoiceCallCenter,
                     backgroundExecution: any BackgroundExecution, uploadContinuation: any UploadContinuation,
                     gatewayPolicy: SharedGatewayPolicy, storage: HostStorage = .live, htmlVisuals: HTMLVisualServices, dictationVoices: DictationVoiceProfiles) {
        self.init(host: GatewayHostConfiguration(id: UUID(), name: "Preview", hostname: "127.0.0.1",
            port: 1, authToken: "preview", transport: .trustedNetwork),
            chatDefaults: chatDefaults, modelPickerPreferences: modelPickerPreferences, syncedPreferences: syncedPreferences,
            voiceCalls: voiceCalls, backgroundExecution: backgroundExecution, uploadContinuation: uploadContinuation,
            gatewayPolicy: gatewayPolicy, storage: storage,
            htmlVisuals: htmlVisuals, dictationVoices: dictationVoices)
    }

    init(host: GatewayHostConfiguration, chatDefaults: UserDefaults = AppStorageScope.current.defaults,
         modelPickerPreferences: ModelPickerPreferences, syncedPreferences: SyncedPreferenceStore, haptics: HapticService = .shared,
         voiceCalls: VoiceCallCenter, backgroundExecution: any BackgroundExecution, uploadContinuation: any UploadContinuation,
         gatewayPolicy: SharedGatewayPolicy,
         storage: HostStorage = .live, deviceTools: DeviceToolHost? = nil, htmlVisuals: HTMLVisualServices, dictationLibrary: SharedDictationLibrary? = nil,
         dictationVoices: DictationVoiceProfiles, browserDictationRole: BrowserDictationRole? = nil) {
        self.backgroundExecution = backgroundExecution
        self.browserDictationRole = browserDictationRole
        self.gatewayPolicy = gatewayPolicy
        self.haptics = haptics
        self.realtimeVoice = voiceCalls.call
        self.chatDefaults = chatDefaults
        self.modelPickerPreferences = modelPickerPreferences
        let drafts = ComposerDraftStore(
            directory: storage.directory(for: .target(hostID: host.id)).appending(path: "drafts"),
            dictationStaging: .init(root: DictationStaging.root(in: storage), hostID: host.id)
        )
        self.drafts = drafts
        let routes = GatewayRoutes(host: host, directory: storage.directory(for: .host(host.id)),
            relayStorage: KeychainGatewayCredentials(scope: .relayRoute(hostID: host.id)),
            policy: gatewayPolicy, observeLocalNetwork: GatewayRoutes.observeLocalNetwork)
        self.fileImports = FileAttachmentImports(host: host, drafts: drafts, staging: UploadStaging(
            directory: storage.directory(for: .target(hostID: host.id)).appending(path: "upload-staging")
        ), client: GatewayUploadClient(routes: routes), continuation: uploadContinuation)
        self.host = host
        self.hostDisplayName = host.displayName
        let speechAccess = GatewaySpeechAccess(host: host, routes: routes)
        let recordings = storage.root == HostStorage.live.root
            ? DictationRecordingStore<ExecutionTarget>.app
            : DictationRecordingStore<ExecutionTarget>.located(in: storage)
        self.voice = VoiceInputController(access: speechAccess, owner: ExecutionTarget(hostID: host.id),
            transcriber: RemoteCoderTranscriptionService(access: speechAccess), recordings: recordings, haptics: haptics, library: dictationLibrary,
            voices: dictationVoices, configuration: { .current(defaults: chatDefaults) })
        let call = voiceCalls.call
        let callOwner = ExecutionTarget(hostID: host.id)
        let browserBinding: BrowserDictationConnection?
        #if os(macOS)
        if let browserDictationRole {
            let service = BrowserDictationService(host: host, routes: routes, access: speechAccess, files: browserDictationRole.files,
                library: dictationLibrary, voices: dictationVoices, defaults: chatDefaults)
            browserBinding = BrowserDictationConnection(host: browserDictationRole.host,
                enabled: { browserDictationRole.enabled }, execute: { request in
                    return try await service.execute(request)
                })
        } else { browserBinding = nil }
        #else
        browserBinding = nil
        #endif
        let gateway = Self.makeGatewayClient(for: host, routes: routes, deviceTools: deviceTools, browserDictation: browserBinding,
            holdsConnection: { call.isActive(for: callOwner) || browserDictationRole?.holdsConnection == true })
        self.gateway = gateway
        self.turnStops = TurnStops(gateway: gateway)
        let codexModels = CodexModelCatalogService(
            directory: storage.directory(for: .target(hostID: host.id)),
            loadPage: { cursor in try await gateway.listModels(cursor: cursor) }
        )
        self.codexModels = codexModels
        let modelCatalog = TargetModelCatalog(
            service: codexModels,
            preferences: modelPickerPreferences, defaults: chatDefaults)
        self.modelCatalog = modelCatalog
        let hostServices = HostServices(host: host, routes: routes, speech: speechAccess,
            gateway: gateway,
            htmlVisuals: htmlVisuals, syncedPreferences: syncedPreferences, defaults: chatDefaults)
        self.hostServices = hostServices
        self.fileOpener = HostFileOpener(access: hostServices.files, canPreview: HostFileOpener.quickLookCanPreview)
        let historyCache = storage.root == HostStorage.live.root ? HistoryPageCache.shared
            : HistoryPageCache(directory: storage.directory(for: .device).appending(path: "history-pages"))
        let historyService = GatewayHistoryService(gateway: gateway, cache: historyCache)
        self.historyService = historyService
        self.observation = ConversationObservationCoordinator(gateway: gateway, history: historyService, capacity: Self.presentingScreenCapacity)
        let storageDirectory = storage.directory(for: .target(hostID: host.id))
        self.conversationList = ConversationList(
            service: historyService,
            marksRemote: gateway,
            hostID: host.id,
            threadStore: ConversationHeaderStore.scoped(to: ExecutionTarget(hostID: host.id), storage: storage),
            marksStore: ConversationMarksStore(directory: storageDirectory),
            defaults: chatDefaults
        )
        self.metadataService = ConversationMetadataService(
            remote: gateway,
            store: ConversationMetadataStore(hostID: host.id, storage: storage)
        )
        let sessionIndex = ConversationIndex(hostID: host.id, storage: storage)
        self.sessionIndex = sessionIndex
        self.conversations = ConversationSessions(
            hostID: host.id, sessionIndex: sessionIndex, contentSubscriptions: gateway, storage: storage,
            projectionSignposter: AppPerformanceDiagnostics.signposter
        )
        self.voiceHistoryStore = RealtimeVoiceHistoryStore(hostID: host.id, storage: storage)
        self.directories = hostServices.directories
        self.availability = HostAvailabilityTracker(hostID: host.id, defaults: chatDefaults)
        _ = lifecycle.handle(.browserDictationHost(browserDictationRole?.enabled == true))
        renderedMessages.presentedIDs = { [weak self] in self?.presentedRenderIDs ?? [] }
        startCodexModelCacheLoad()
    }

    /// Capture before suspension. Returning to an old host/scene does not revive its feedback.
    func feedbackForCurrentConversation() -> (HapticEvent) -> Void {
        guard let screen = primaryScreen else { return { _ in } }
        let conversationID = screen.currentConversationID
        let visibility = feedbackVisibilityGeneration
        let presentation = screen.transcriptIdentity
        let scene = lifecycle.generation
        let wasVisible = screen.presentation.presented && isSceneActive && acceptsWork
        return { [weak self, weak screen] event in
            guard let self, let screen, wasVisible, self.acceptsWork, screen.presentation.presented, self.isSceneActive,
                  self.feedbackVisibilityGeneration == visibility, self.lifecycle.generation == scene,
                  screen.currentConversationID == conversationID, screen.transcriptIdentity == presentation else { return }
            self.haptics.play(event)
        }
    }

    // MARK: - Lifecycle

    /// Bootstrap suspends many times, and its host can be removed or reconfigured
    /// in between. Every resume rechecks retirement, so a model whose host is gone
    /// cannot restart polling, sync a token or publish into its replacement.
    func prepareIfNeeded() async {
        guard acceptsWork else { return }
        #if os(macOS) && RC_PERF_HARNESS
        if PerfBuild.isDisabled("lifetimePreparation") {
            if !ownedTasks.isRunning(.preparation) {
                ownedTasks.start(.preparation) { [weak self] in await self?.prepareHost() }
            }
            await ownedTasks.value(.preparation)
            return
        }
        #endif
        await preparation.prepare { [weak self] in await self?.prepareHost() }
    }

    private func prepareHost() async {
        guard acceptsWork else { return }
        PerfBuild.count("host.prepareStarted")
        let started = ContinuousClock.now
        logger.notice("host preparation started host=\(self.hostID.uuidString)")
        _ = lifecycle.handle(.hostPrepared)
        if lifecycle.needsGatewayLoops {
            eventPump.startIfNeeded()
            directories.startIfNeeded()
        }
        if lifecycle.browserDictationHostActive { eventPump.startForBrowserDictation() }
        startHistoryAutoRefreshIfNeeded()
        guard acceptsWork else { return }

        if remoteHomePath == nil {
            _ = try? await directories.resolveHomePath()
            guard acceptsWork else { return }
        }
        for screen in screens { screen.adoptRemoteHomeAsWorkingDirectoryIfUnset() }

        if !ownedTasks.isRunning(.metadataStatus) {
            let stream = await metadataService.statuses()
            guard acceptsWork else { return }
            ownedTasks.start(.metadataStatus) { [weak self] in
                for await status in stream {
                    guard let self, self.acceptsWork, !Task.isCancelled else { return }
                    self.metadataStatus = status
                }
            }
        }
        let metadataStarted = ContinuousClock.now
        await metadataService.bootstrap()
        guard acceptsWork else { return }
        await refreshMetadataForCurrentConnection()
        guard acceptsWork else { return }
        let metadataMs = metadataStarted.duration(to: .now) / .milliseconds(1)
        let historyStarted = ContinuousClock.now
        await conversationList.bootstrap()
        guard acceptsWork else { return }
        let historyMs = historyStarted.duration(to: .now) / .milliseconds(1)
        let elapsedMs = started.duration(to: .now) / .milliseconds(1)
        logger.notice("host preparation completed host=\(self.hostID.uuidString) elapsedMs=\(elapsedMs) metadataMs=\(metadataMs) historyMs=\(historyMs)")
    }

    /// The live mapping this model actually reads, so migrated timelines can be
    /// checked against the running model rather than only against the file.
    func conversationID(forThreadID threadID: String) async -> UUID? {
        await sessionIndex.conversationID(for: threadID)
    }

    private func presentedChanged(_ presented: Bool, effects: [TargetLifecycle.Effect]) {
        publishDirectoryVisibility(presented)
        feedbackVisibilityGeneration += 1
        reconcileObservation()
        if presented {
            warmConversationsIfIdle()
            run(effects)
        } else {
            fileOpener.leaveScreen()
            ownedTasks.cancel(.warmConversations)
            drafts.requestFlush()
        }
        notifyActiveSessionChange()
    }

    private func publishDirectoryVisibility(_ visible: Bool) {
        directories.setVisible(visible, owner: directoryVisibilityOwner)
    }

    func presentFailure(_ message: String, conversationID: UUID) {
        guard acceptsWork else { return }
        presentingScreens.first { $0.currentConversationID == conversationID }?.present(.conversation(message))
    }

    func applyHostRename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        hostDisplayName = trimmed.isEmpty ? host.connectionSummary : trimmed
    }

    func handleScenePhaseActive() async {
        guard acceptsWork else { return }
        logger.notice("scenePhase active before state update: \(self.liveActivityDebugSummary())")
        let effects = lifecycle.handle(.appPhase(.active))
        fileImports.resumeWaiting()
        await gateway.resumeLivenessChecks()
        reconcileObservation()
        for screen in presentingScreens {
            screen.dictation.refreshRecoverable()
            screen.refreshChangeSummary()
        }
        await perform(effects)
        if lifecycle.foreground == .deferred {
            logger.notice("scenePhase active deferred gateway refresh for hidden idle context")
        }
    }

    var ownsActiveVoiceCall: Bool {
        realtimeVoice.isActive(for: target)
    }

    private func refreshGatewayAfterForeground(generation: Int) async {
        // Everything below suspends. `isLive` is what keeps a foreground pass
        // that finished after the app was backgrounded (or after this host was
        // removed) from restarting prefetching, polling and transcript refreshes.
        let isLive = { [weak self] in
            guard let self else { return false }
            return !Task.isCancelled && self.lifecycle.isCurrent(generation)
        }
        guard isLive() else { return }
        eventPump.startIfNeeded()
        scheduleRouteMove()
        // Folder discovery has no dependency on restoring an existing chat.
        // Keep it structured and generation-scoped, but let both make progress.
        async let directoryRefresh: Void = refreshForegroundDirectory(generation: generation)
        // Discover active turns before the transcript refreshes below depend on them.
        await fetchActiveTurnsOnce()
        guard isLive() else { return }
        await refreshMetadataForCurrentConnection()
        await refreshActiveConversationAfterDisconnectIfNeeded()
        guard isLive() else { return }
        await refreshTranscriptOnForegroundIfNeeded()
        logger.notice("scenePhase active completed: \(self.liveActivityDebugSummary())")
        await directoryRefresh
    }

    private func refreshForegroundDirectory(generation: Int) async {
        if isVisible { await directories.triggerForegroundRefresh() }
        guard !Task.isCancelled, lifecycle.isCurrent(generation) else { return }
        for screen in screens { screen.adoptRemoteHomeAsWorkingDirectoryIfUnset() }
    }

    private func refreshMetadataForCurrentConnection() async {
        let generation = lifecycle.generation
        guard let connection = await gateway.connectionIdentity,
              acceptsConnectionReports, lifecycle.isCurrent(generation) else { return }
        await metadataService.refreshInBackground(context: .init(connectionID: connection, foregroundGeneration: generation))
    }

    // MARK: - Screens

    func makeScreen(newChat: UUID) -> ChatScreenModel {
        let screen = ChatScreenModel(target: self, newChat: newChat)
        registeredScreens.removeAll { $0.screen == nil }
        registeredScreens.append(WeakScreen(screen: screen))
        synchronizeHeaderProtection()
        screen.resumeStagedUploads()
        return screen
    }

    func releaseScreen(_ screen: ChatScreenModel) {
        registeredScreens.removeAll { $0.screen == nil || $0.screen === screen }
        synchronizeHeaderProtection()
    }

    var screens: [ChatScreenModel] { registeredScreens.compactMap(\.screen) }

    var presentingScreens: [ChatScreenModel] {
        let presenting = screens.filter { $0.presentation.presented }
        return presenting.filter { $0.presentation.key } + presenting.filter { !$0.presentation.key }
    }

    /// The key window's screen, else any presenting one: it owns the audio route,
    /// the voice call and the haptic capture that has no originating screen.
    private var primaryScreen: ChatScreenModel? { presentingScreens.first ?? screens.first }

    private func screenShowing(_ threadID: String) -> ChatScreenModel? {
        presentingScreens.first { $0.activeSessionID == threadID } ?? screens.first { $0.activeSessionID == threadID }
    }

    private func refreshChangeSummaries(showing threadID: String) {
        let address = ConversationAddress(hostID: hostID, threadID: threadID)
        for screen in presentingScreens where screen.activeSessionID == threadID
            || screen.conversationAgents?.agents.contains(where: { $0.address(localHostID: hostID) == address }) == true {
            screen.refreshChangeSummary()
        }
    }

    private func isShown(_ threadID: String) -> Bool {
        screens.contains { $0.activeSessionID == threadID }
    }

    private func isPresenting(_ threadID: String) -> Bool {
        presentingScreens.contains { $0.activeSessionID == threadID }
    }

    private var shownThreadIDs: Set<String> { Set(screens.compactMap(\.activeSessionID)) }

    private var aggregatePresentation: TargetPresentation {
        let presenting = presentingScreens
        return TargetPresentation(presented: !presenting.isEmpty, key: presenting.contains { $0.presentation.key },
                                  drawerOpen: screens.contains { $0.presentation.drawerOpen })
    }

    /// The workspace shows exactly one model per window; the rest keep their
    /// connections, drafts and running turns without publishing device-wide state.
    func screenPresentationChanged() {
        guard acceptsWork else { return }
        let next = aggregatePresentation
        guard lifecycle.presentation != next else { return }
        let previous = lifecycle.presentation
        let effects = lifecycle.handle(.presentation(next))
        if next.presented != previous.presented { presentedChanged(next.presented, effects: effects) } else { reconcileObservation() }
        if next.drawerOpen != previous.drawerOpen {
            historyDrawerVisibilityChanged()
            for screen in screens { screen.publishSeenCompletion() }
        }
    }

    private func historyDrawerVisibilityChanged() {
        requestAddedQuestionScopes()
        if !isHistoryDrawerOpen { stopHistoryAutoRefresh() }
    }

    func historyDrawerOpened() async {
        guard acceptsWork, isSceneActive, isHistoryDrawerOpen else { return }
        await fetchActiveTurnsOnce()
        guard acceptsWork, isSceneActive, isHistoryDrawerOpen, !Task.isCancelled else { return }
        await conversationList.refreshIfStale()
        startHistoryAutoRefreshIfNeeded()
    }

    // MARK: - VoiceCallHost

    private func voiceScreen() throws -> ChatScreenModel {
        guard let primaryScreen else {
            throw VoiceCallUnavailable(message: "Open a window for this host to continue the voice call.")
        }
        return primaryScreen
    }

    func prepareRealtimeVoiceConversation() async throws -> RealtimeVoiceConversationContext {
        try await voiceScreen().prepareRealtimeVoiceConversation()
    }

    func refreshRealtimeVoiceConversation(
        _ context: RealtimeVoiceConversationContext, using voiceGateway: GatewayClient
    ) async throws -> RealtimeVoiceConversationContext {
        try await voiceScreen().refreshRealtimeVoiceConversation(context, using: voiceGateway)
    }

    func readIncomingVoiceSettings(_ context: RealtimeVoiceConversationContext,
                                   using voiceGateway: GatewayClient,
                                   ownsCall: @escaping @MainActor () -> Bool,
                                   readThread: @escaping @Sendable (String) async throws -> CodexAppServerV2.ThreadReadResponse)
        async -> VoiceIncomingSettingsRead {
        guard let primaryScreen else { return VoiceIncomingSettingsRead(context: context, readModelAndEffort: false, readFastMode: false) }
        return await primaryScreen.readIncomingVoiceSettings(context, using: voiceGateway, ownsCall: ownsCall, readThread: readThread)
    }

    func discardProvisionalRealtimeVoiceConversation(threadID: String?) async {
        await primaryScreen?.discardProvisionalRealtimeVoiceConversation(threadID: threadID)
    }

    func voiceCallTitle(threadID: String) -> String? {
        if let pinned = conversationList.pinnedName(for: threadID) { return pinned }
        return conversationList.header(id: threadID)?.title
    }

    func setVoiceModeActive(_ active: Bool) {
        guard isVoiceModeActive != active else { return }
        VoiceModeDiagnostics.log("voice mode model active=\(active) appBackground=\(isInBackground)")
        if active { ownedTasks.cancel(.warmConversations) }
        handleLifecycle(.voiceCall(active))
    }

    func handleScenePhaseInactive() async {
        let effects = lifecycle.handle(.appPhase(.inactive))
        reconcileObservation()
        await perform(effects)
    }

    func handleScenePhaseBackground() async {
        let effects = lifecycle.handle(.appPhase(.background))
        fileOpener.cancelDownload()
        drafts.requestFlush()
        ownedTasks.cancel(.routeMove)
        for screen in screens { screen.changeSummary?.stop() }
        reconcileObservation()
        for screen in screens {
            screen.historyEdges.cancelReads()
            screen.historyOpenSignpost.abandon(.cancelled)
        }
        logger.notice("scenePhase background before branch: \(self.liveActivityDebugSummary())")
        if !lifecycle.browserDictationHostActive { await gateway.suspendLivenessChecks() }
        await visualStates.flushAll()
        await perform(effects)
        logger.notice("scenePhase background completed: \(self.liveActivityDebugSummary())")
    }

    private func handleLifecycle(_ event: TargetLifecycle.Event) {
        run(lifecycle.handle(event))
    }

    func setBrowserDictationHost(_ enabled: Bool, revision: Int) async {
        guard acceptsWork, !Task.isCancelled, browserDictationRole?.isCurrent(revision, enabled: enabled) == true else { return }
        if enabled {
            let effects = lifecycle.handle(.browserDictationHost(true))
            await gateway.resumeLivenessChecks()
            guard acceptsWork, !Task.isCancelled, browserDictationRole?.isCurrent(revision, enabled: true) == true else { return }
            eventPump.startForBrowserDictation()
            await gateway.browserDictationRoleChanged()
            guard acceptsWork, !Task.isCancelled, browserDictationRole?.isCurrent(revision, enabled: true) == true else { return }
            await perform(effects)
        } else {
            await gateway.browserDictationRoleChanged()
        }
    }

    func browserDictationDidDrain(revision: Int) async {
        guard acceptsWork, !Task.isCancelled, browserDictationRole?.isCurrent(revision, enabled: false) == true else { return }
        let effects = lifecycle.handle(.browserDictationHost(false))
        eventPump.releaseBrowserDictation()
        if lifecycle.isBackgrounded {
            await gateway.suspendLivenessChecks()
            guard acceptsWork, !Task.isCancelled, browserDictationRole?.isCurrent(revision, enabled: false) == true else { return }
        }
        await perform(effects)
    }

    private func run(_ effects: [TargetLifecycle.Effect]) {
        guard !effects.isEmpty else { return }
        ownedTasks.start(.lifecycle) { [weak self] in await self?.perform(effects) }
    }

    /// Effects are computed before their awaits, so each one that depends on the
    /// scene phase or the background hold first checks the reducer still wants it.
    private func perform(_ effects: [TargetLifecycle.Effect]) async {
        for effect in effects {
            guard !Task.isCancelled else { return }
            switch effect {
            case .startLoops:
                startHistoryAutoRefreshIfNeeded()
                scheduleRouteMove()
            case .stopLoops:
                guard !lifecycle.isSceneLive else { continue }
                stopHistoryAutoRefresh()
                directories.suspendRefreshLoop()
            case .refreshForeground(let generation):
                await refreshGatewayAfterForeground(generation: generation)
            case .holdAssertion:
                guard lifecycle.hold == .assertion else { continue }
                backgroundExecution.hold(named: "RemoteCoder.BackgroundGrace") { [weak self] in self?.handleLifecycle(.graceExpired) }
            case .beginGrace:
                guard lifecycle.hold == .grace else { continue }
                logger.notice("background grace starting 25s timer")
                backgroundExecution.holdWithGrace(named: "RemoteCoder.BackgroundGrace", for: .seconds(25)) { [weak self] in
                    self?.handleLifecycle(.graceExpired)
                }
            case .endGrace:
                guard lifecycle.hold != .assertion, lifecycle.hold != .grace else { continue }
                backgroundExecution.release()
            case .disconnect:
                guard lifecycle.hold == .disconnected else { continue }
                await disconnectForBackground()
            case .flush:
                await flushPersistentState()
            }
        }
    }

    enum TerminationDraftSave {
        case live
        case retirement(Task<Bool, Never>)
        case failedRetirement
    }

    func beginTermination(draftSave: TerminationDraftSave) {
        guard terminationTask == nil else { return }
        let retiring = retirementTask
        drafts.quiesce()
        voice.beginQuiescing()
        _ = lifecycle.handle(.quiesce)
        ownedTasks.quiesce()
        dispatcher.quiesce()
        conversationList.quiesce()
        let shown = screens
        let running = preparation.quiesce() + questions.quiesce() + eventPump.stop()
            + observation.quiesce() + fileImports.quiesce()
        for screen in shown { screen.beginQuiescing() }
        backgroundExecution.release()
        directories.suspendRefreshLoop()
        pendingTerminationOperation = "Gateway and admitted work"
        terminationTask = Task { [self] in
            defer { pendingTerminationOperation = nil }
            await gateway.disconnect()
            await retiring?.value
            for task in running { await task.value }
            await observation.finishQuiescing()
            pendingTerminationOperation = "Host tasks"
            await ownedTasks.drain()
            pendingTerminationOperation = "Turn dispatch"
            await dispatcher.drain()
            pendingTerminationOperation = "Question commands"
            await questions.drain()
            pendingTerminationOperation = "Conversation marks"
            await conversationList.drain()
            var failures: [String] = []
            pendingTerminationOperation = "Dictation recording"
            do { try await voice.quiesceForTermination() }
            catch { failures.append("Dictation recording: " + error.localizedDescription) }
            for screen in shown {
                if let failure = await screen.finishQuiescing() { failures.append("Dictation recording: " + failure) }
            }
            pendingTerminationOperation = "Pending sends"
            await drafts.drainSubmissions()
            pendingTerminationOperation = "Drafts"
            let draftsSaved: Bool
            switch draftSave {
            case .live: draftsSaved = await drafts.flush()
            case .retirement(let task): draftsSaved = await task.value
            case .failedRetirement: draftsSaved = false
            }
            if !draftsSaved { failures.append("Drafts: " + (drafts.errorMessage ?? "Save failed")) }
            pendingTerminationOperation = "Conversation checkpoints"
            let checkpoints = await conversations.flush()
            failures += checkpoints.map { "Conversation checkpoint \($0.conversationID): \($0.reason)" }
            pendingTerminationOperation = "Conversation marks"
            if !(await conversationList.flushMarks()) { failures.append("Conversation marks: Save failed") }
            pendingTerminationOperation = "Conversation headers"
            await conversationList.flushHeaders()
            pendingTerminationOperation = "Voice history"
            if !(await voiceHistoryStore.flush()) { failures.append("Voice history: Save failed") }
            var reported: Set<String> = []
            return failures.filter { reported.insert($0).inserted }.map { hostDisplayName + ": " + $0 }
        }
    }

    func flushForTermination() async -> [String] {
        beginTermination(draftSave: .live)
        return await terminationTask?.value ?? []
    }

    func resumeAfterTermination() {
        terminationTask = nil
        guard lifecycle.phase == .quiescing else { return }
        _ = lifecycle.handle(.resume)
        ownedTasks.resume()
        dispatcher.resume()
        drafts.resume()
        voice.resumeAfterTermination()
        observation.resume()
        questions.resume()
        conversationList.resume()
        for screen in screens { screen.resumeAfterTermination() }
    }

    private func flushPersistentState() async {
        _ = await drafts.flush()
        await conversations.flush()
        await conversationList.flushMarks()
        await conversationList.flushHeaders()
        await voiceHistoryStore.flush()
    }

    /// The synchronous half of retirement, and the fence the whole design rests
    /// on: it must complete before the workspace removes this model, so no
    /// suspended work can resume, restart polling, send a turn or publish
    /// device-wide state into the replacement that takes this host's id.
    ///
    /// This also replaces the old `handleActiveHostChange()`: a model is never
    /// rebound to another address, so the page reads, warm ledger and visible-turn
    /// bookkeeping that used to be reset on a host switch are released here.
    func beginRetirement() {
        guard isRetired == false else { return }
        conversationList.retireHeaderReads()
        conversationList.quiesce()
        let separatelyOwned = [questions.stop()].compactMap { $0 }
            + screens.flatMap { $0.retire() }
        for task in separatelyOwned { task.cancel() }
        ownedTasks.quiesce()
        let preferenceExchange = hostServices.preferenceExchange.retire()
        let running = preparation.retire() + dispatcher.cancelAll() + separatelyOwned
            + [preferenceExchange].compactMap { $0 }
        drafts.requestFlush()
        _ = lifecycle.handle(.retire)
        fileOpener.leaveScreen()
        reconcileObservation()
        renderedMessages.retire()
        for screen in screens {
            screen.pendingSettings.removeAll()
            screen.historyOpenSignpost.abandon(.cancelled)
        }
        publishDirectoryVisibility(false)
        cancelActivityReads()
        conversationWarmer.clear()
        stopHistoryAutoRefresh()
        for screen in screens { screen.cancelResumeConversationLoad() }
        fileImports.beginRetirement()
        turnsChanged(turns.removeAll())
        conversationActivity = ConversationActivity()
        availability.connectivityChanged(.disconnected, runningTasks: 0)
        availability.retire()
        eventPump.stop()
        backgroundExecution.release()
        retirementTask = Task {
            await conversationList.finishHeaderRetirement()
            if realtimeVoice.callOwner == target { await realtimeVoice.stop() }
            await voiceHistoryStore.flush()
            // Fail current RPC waiters before joining the tasks that await them.
            await gateway.retire()
            await conversationList.drain()
            await metadataService.retire()
            await fileImports.retire()
            hostServices.registration.retire()
            await directories.retire()
            await hostServices.routes.retire()
            await observation.retire()
            await questions.drain()
            await ownedTasks.drain()
            for task in running { await task.value }
            await drafts.drainSubmissions()
            await conversations.retire()
            await conversationList.flushMarks()
            await historyService.invalidateAll()
        }
    }

    /// Admission is closed synchronously; completion is shared by every caller.
    @discardableResult
    func retire() async -> Bool {
        beginRetirement()
        await retirementTask?.value
        return await drafts.retire()
    }

    // MARK: - Background

    private func liveActivityDebugSummary() -> String {
        "bg=\(isInBackground) activeTaskCount=\(turns.liveActivityTaskCount) jobs=\(turns.jobs.count) activeTurns=\(turns.trackedThreadIDs.count) pendingRefresh=\(transcriptRecovery.markCount)"
    }


    private func disconnectForBackground() async {
        logger.notice("disconnectForBackground start: \(self.liveActivityDebugSummary())")
        eventPump.stop()
        ownedTasks.cancel(.routeMove)
        cancelActivityReads()
        conversationList.suspendMarksSync()
        availability.connectivityChanged(.disconnected, runningTasks: 0)
        // Clear our local guardrail immediately so reconnects can resume via the background listener.
        recoverDispatchedTurnsAfterConnectionLoss()
        turns.endAllDispatched()
        backgroundExecution.release()
        await gateway.disconnect()
        logger.notice("disconnectForBackground completed")
    }

    private func startHistoryAutoRefreshIfNeeded() {
        guard acceptsWork, isSceneActive, isHistoryDrawerOpen, !ownedTasks.isRunning(.historyAutoRefresh) else { return }

        ownedTasks.start(.historyAutoRefresh) { [weak self] in
            let warmsAfter = ContinuousClock.now + Self.warmingDwell
            while !Task.isCancelled {
                guard let self, self.acceptsWork, self.isSceneActive, self.isHistoryDrawerOpen else { return }
                await self.conversationList.refreshIfStale()
                do { try await Task.sleep(until: warmsAfter, clock: .continuous) }
                catch { return }
                guard self.acceptsWork, self.isSceneActive, self.isHistoryDrawerOpen else { return }
                self.warmConversationsIfIdle()
                do { try await Task.sleep(for: self.conversationList.automaticRefreshDelay()) }
                catch { return }
            }
        }
    }

    // MARK: - Conversation warming

    /// Prefetches the opening tails of every unsettled conversation in rank order
    /// at background priority and queues their HTML visuals; the top two also get
    /// a session, rendered Markdown and agent lists, so opening one paints from cache.
    @discardableResult
    func warmConversationsIfIdle() -> Task<Void, Never>? {
        guard shouldWarmConversations() else { return nil }
        warmingRequested = true
        if let running = ownedTasks.task(.warmConversations) { return running }
        return ownedTasks.startBackground(.warmConversations) { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.shouldWarmConversations(), self.warmingRequested {
                self.warmingRequested = false
                let unsettled = self.unsettledConversationsByRank()
                let top = unsettled.prefix(2).map(\.id).filter(self.recentConversations.admitsWarmed)
                let hot = top.filter { self.turns.turn(forThread: $0) == nil }
                let candidates = unsettled.filter(self.conversationWarmer.needsWarm)
                let agentCandidates = top.filter {
                    self.supports(.agents, threadID: $0) && self.recentConversations.agents(threadID: $0) == nil
                }
                guard !candidates.isEmpty || !agentCandidates.isEmpty else { continue }
                let ranks = unsettled.prefix(5).enumerated().map { "\($0.offset + 1):\($0.element.id)" }.joined(separator: ",")
                self.logger.notice("warm selection ranked=\(unsettled.count) candidates=\(candidates.count) ranks=\(ranks)")
                await self.conversationWarmer.warm(Array(candidates), hot: Set(hot), agentThreadIDs: agentCandidates)
            }
        }
    }

    private func unsettledConversationsByRank() -> [ConversationHeader] {
        let marks = conversationList.marks
        let activity = historyActivityStates
        let questionAskTimes = questionAskTimesByThreadID
        let waitingSince = waitingSinceByThreadID(in: activity)
        let settlementEdits = conversationList.settlementEdits
        let now = Int64(Date.now.timeIntervalSince1970)
        return conversationList.threads.compactMap { thread -> (thread: ConversationHeader, rank: ConversationDrawerRank)? in
            guard !thread.isDelegatedAgent, !isShown(thread.id) else { return nil }
            let rank = ConversationDrawerRank(thread, activity: activity[thread.id],
                questionAskTimes: questionAskTimes[thread.id] ?? [], waitingSince: waitingSince[thread.id],
                marks: marks, settlementEdit: settlementEdits[thread.id] ?? 0, at: now)
            guard !rank.isSettled, rank.isLive || marks.purpose(of: thread.id) != .probe else { return nil }
            return (thread, rank)
        }
        .sorted { ($0.rank.tier.rawValue, $1.rank.recency) < ($1.rank.tier.rawValue, $0.rank.recency) }
        .map(\.thread)
    }

    var mayWarm: Bool { shouldWarmConversations() }

    var presentedConversationIDs: Set<UUID> { Set(screens.map(\.currentConversationID)) }

    func selectionIsCurrent(revision: UInt64, threadID: String) -> Bool {
        screenShowing(threadID)?.selectionIsCurrent(revision: revision, threadID: threadID) ?? false
    }

    func supports(_ feature: AntigravityFeature, provider: AgentProvider) -> Bool {
        provider != .antigravity || antigravityStatus?.features.contains(feature) == true
    }

    func supports(_ feature: AntigravityFeature, threadID: String) -> Bool {
        if let header = switchDirectory.header(for: threadID) {
            let action: ConversationSwitchHeader.Action? = switch feature {
            case .titleRegeneration: .rename
            case .compaction: .compact
            case .fork: .fork
            case .changes: .changes
            case .queue: .queue
            case .voice: .voice
            case .agents: nil
            }
            if let allowed = action.flatMap(header.allows) { return allowed }
        }
        return supports(feature, provider: AgentProvider.provider(forThreadID: threadID))
    }

    func supportsQueue(threadID: String) -> Bool {
        if let allowed = switchDirectory.header(for: threadID)?.allows(.queue) { return allowed }
        switch AgentProvider.provider(forThreadID: threadID) {
        case .codex: return true
        case .claude: return directories.information?.claudeQueue == true
        case .antigravity: return supports(.queue, threadID: threadID)
        }
    }

    func forksAtTurnBoundaries(threadID: String) -> Bool {
        switchDirectory.forksAtTurnBoundaries(threadID: threadID) || supportsItemForks(threadID: threadID)
    }

    func supportsItemForks(threadID: String) -> Bool {
        let header = switchDirectory.header(for: threadID)
        if header?.allows(.fork) == false { return false }
        switch header?.switched == true ? .antigravity : AgentProvider.provider(forThreadID: threadID) {
        case .codex: return directories.information?.codexItemFork == true
        case .claude: return directories.information?.claudeItemFork == true
        case .antigravity: return directories.information?.antigravityItemFork == true
        }
    }

    func switchedConversation(threadID: String) -> ConversationSwitchHeader? {
        switchDirectory.switchedHeader(for: threadID)
    }

    func acceptSwitchHeader(_ header: ConversationSwitchHeader, authoritative: Bool) {
        guard acceptsWork else { return }
        let replayedBefore = switchDirectory.replaysFromGatewayHistory(threadID: header.threadId)
        guard switchDirectory.accept(header, authoritative: authoritative) else { return }
        let modes = switchDirectory.observationModes
        Task { [conversations] in await conversations.setObservationModes(modes) }
        for screen in screens where screen.activeSessionID == header.threadId {
            screen.adoptSwitchHeader(header)
            screen.followChangeSummary()
        }
        guard replayedBefore != (header.observationMode == .gateway) else { return }
        reconcileObservation()
        guard header.observationMode == .gateway else { return }
        for screen in screens where screen.activeSessionID == header.threadId {
            guard let owner = screen.selectedConversation else { continue }
            ownedTasks.start(.historyInvalidation(header.threadId)) { [weak self] in
                await self?.replayOpenedGatewayTurn(threadID: header.threadId, owner: owner)
            }
        }
    }

    func switchSelectionConflicted(threadID: String) {
        Task { [weak self] in
            do { _ = try await self?.resolveSwitchHeader(threadID: threadID) } catch {
                self?.logger.notice("Could not reread conversation selection thread=\(threadID): \(error.localizedDescription)")
            }
        }
    }

    func resolveSwitchHeader(threadID: String) async throws -> ConversationSwitchHeader? {
        guard let header = try await gateway.resolveConversationIfSupported(threadID: threadID),
              !Task.isCancelled, acceptsWork else { return nil }
        acceptSwitchHeader(header, authoritative: true)
        return switchDirectory.header(for: threadID)
    }

    private func rereadSwitchHeader(threadID: String) {
        guard switchDirectory.switchedHeader(for: threadID) != nil else { return }
        readSwitchHeader(threadID: threadID)
    }

    private func readSwitchHeader(threadID: String) {
        ownedTasks.start(.switchHeaderRead(threadID)) { [weak self] in
            guard let self else { return }
            do {
                _ = try await resolveSwitchHeader(threadID: threadID)
            } catch {
                guard !Task.isCancelled else { return }
                logger.notice("Could not reread conversation execution thread=\(threadID): \(error.localizedDescription)")
            }
        }
    }

    func queueSupport(threadID: String) async -> Bool? {
        if let allowed = switchDirectory.header(for: threadID)?.allows(.queue) { return allowed }
        return switch AgentProvider.provider(forThreadID: threadID) {
        case .codex: true
        case .claude: await directories.resolveInformation().map { $0.claudeQueue == true }
        case .antigravity: antigravityStatus.map { $0.features.contains(.queue) }
        }
    }

    func refreshAgents(threadID: String) async {
        let agents = agentsModel(threadID: threadID)
        recentConversations.recordWarmed(agents)
        await agents.refreshIfNeeded()
    }

    func didWarm(_ snapshot: ConversationSnapshot, session: ConversationSession) {
        recentConversations.recordWarmed(snapshot, session: session)
        renderedMessages.ensureRendered(snapshot.messages)
    }

    func finishLaunchRead(of threadID: String) {
        if launchReadThreadID == threadID { launchReadThreadID = nil }
    }

    func readLaunchConversation(_ thread: ConversationHeader) {
        launchReadThreadID = thread.id
        ownedTasks.startConcurrent(.launchOpening) { [conversations, historyService] in
            async let stored = historyService.cachedConversation(header: thread)
            let session = await conversations.session(threadID: thread.id)
            guard (try? await session.restore()) != nil else { return }
            let read = await session.beginHistoryRead()
            guard !read.holdsLatest, let stored = await stored else { return }
            _ = await session.merge(stored, read: read)
        }
    }

    var htmlVisualPreparationContext: HTMLVisualPreparationContext? {
        backgroundPreparationScreen?.htmlVisualPreparation.backgroundPreparationContext
    }

    private var backgroundPreparationScreen: ChatScreenModel? {
        presentingScreens.first { $0.htmlVisualPreparation.backgroundPreparationContext != nil }
    }

    func prepareHTMLVisuals(_ references: [HTMLVisualReference]) async -> HTMLVisualPreparationOutcome {
        guard let screen = backgroundPreparationScreen else { return .interrupted }
        return await screen.htmlVisualPreparation.prepareInBackground(references, documents: screen.htmlVisualDocuments)
    }

    /// Kept at the owning model boundary and rechecked after each suspension.
    func shouldWarmConversations(policy: AppEnergyPolicy = .current) -> Bool {
        acceptsWork && isVisible && isSceneActive && !isVoiceModeActive && !policy.conservesEnergy
            && presentingScreens.allSatisfy { $0.loadingTranscriptID == nil && $0.historyEdges.isIdle && $0.historyEdges.allowsPrefetch }
    }

    func handleEnergyPolicyChanged(_ policy: AppEnergyPolicy) {
        if policy.conservesEnergy { ownedTasks.cancel(.warmConversations) }
        else { warmConversationsIfIdle() }
    }

    private var presentedRenderIDs: Set<UUID> { Set(presentingScreens.flatMap(\.renderWindowIDs)) }

    func releaseReusableCaches() {
        ownedTasks.cancel(.warmConversations)
        hostServices.imagePreviews.releaseReusableCaches()
        hostServices.releaseReplyBases()
        recentConversations.removeAll(keeping: shownThreadIDs)
        renderedMessages.trim()
    }

    func cancelConversationWarming() {
        ownedTasks.cancel(.warmConversations)
    }

    private func stopHistoryAutoRefresh() {
        ownedTasks.cancel(.warmConversations)
        ownedTasks.cancel(.historyAutoRefresh)
        conversationList.cancelEventRefresh()
    }

    // MARK: - Gateway Route

    private func scheduleRouteMove() {
        guard let route = gatewayRoute, route != .lan, !isInBackground else { return }
        if routeMoveRunning, routeMoveLoop?.isCancelled == false {
            routeMoveRequested = true
            return
        }
        routeMoveLoop = ownedTasks.start(.routeMove) { [weak self] in
            while !Task.isCancelled, let delay = await self?.moveToPreferredRoute() {
                try? await Task.sleep(for: delay)
            }
        }
    }

    private func moveToPreferredRoute() async -> Duration? {
        routeMoveRequested = false
        routeMoveRunning = true
        defer { if !Task.isCancelled { routeMoveRunning = false } }
        let move = routeMoveAllowed
            ? await gateway.moveToPreferredRoute { [weak self] in self?.routeMoveAllowed ?? false } : .settled
        guard !Task.isCancelled, let route = gatewayRoute, route != .lan else { return nil }
        if routeMoveRequested { return .zero }
        return move == .deferred ? Self.deferredRouteMoveDelay : Self.routeMoveInterval
    }

    private var routeMoveAllowed: Bool {
        lifecycle.needsGatewayLoops && !isInBackground && !realtimeVoice.isActive
            && !screens.contains { turns.isBusy(conversationID: $0.currentConversationID, threadID: $0.activeSessionID) }
    }

    // MARK: - Active Turns (Daemon Snapshot)

    private var allowsActivityReads: Bool { lifecycle.allowsActivityReads }

    func startActivityRefresh() {
        guard allowsActivityReads else { return }
        activityReadRequested = true
        guard !ownedTasks.isRunning(.inventoryRefresh) else { return }
        ownedTasks.start(.inventoryRefresh) { [weak self] in
            while let self, self.activityReadRequested, !Task.isCancelled {
                self.activityReadRequested = false
                await self.fetchAndApplyActiveTurns()
            }
        }
    }

    private func fetchActiveTurnsOnce() async {
        startActivityRefresh()
        await ownedTasks.value(.inventoryRefresh)
    }

    private func fetchAndApplyActiveTurns() async {
        guard !Task.isCancelled else { return }
        let requestedAt = Date.now
        do {
            let snapshot = try await gateway.readActiveTurns()
            guard !Task.isCancelled else { return }
            activityReadFailures = 0
            applyActivity(snapshot, observedAt: requestedAt)
        } catch {
            guard !Task.isCancelled else { return }
            activityReadFailed(error)
        }
    }

    private func cancelActivityReads() {
        ownedTasks.cancel(.inventoryRefresh)
        activityReadRequested = false
        ownedTasks.cancel(.scheduledActivityRead)
        scheduledActivityDue = nil
    }

    private func activityReadFailed(_ error: Error) {
        guard !(error is CancellationError) else { return }
        activityReadFailures += 1
        scheduleActivityRead(after: Self.retryDelay(afterFailures: activityReadFailures))
    }

    func applyActivity(_ snapshot: CodexGatewayDaemon.ActiveTurnsResponse, observedAt: Date) {
        guard acceptsWork else { return }
        if let known = activitySnapshotVersion, known.epoch == snapshot.epoch, snapshot.revision < known.revision { return }
        activitySnapshotVersion = (snapshot.epoch, snapshot.revision)
        reconcileWithDaemonActiveTurns(snapshot, observedAt: observedAt)
    }

    private func scheduleActivityRead(after delay: TimeInterval) {
        guard allowsActivityReads else { return }
        let due = ContinuousClock.now + .seconds(delay)
        if let scheduledDue = scheduledActivityDue, due >= scheduledDue { return }
        scheduledActivityDue = due
        ownedTasks.start(.scheduledActivityRead) { [weak self] in
            try? await Task.sleep(until: due)
            guard let self, !Task.isCancelled else { return }
            self.scheduledActivityDue = nil
            self.startActivityRefresh()
        }
    }

    private static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        min(TimeInterval(1 << min(failures, 5)), 30)
    }

    /// Applies the daemon's authoritative active-turn snapshot. Internal because
    /// `applyActivity` and the busy-state regression tests are its only callers.
    func reconcileWithDaemonActiveTurns(_ reported: CodexGatewayDaemon.ActiveTurnsResponse, observedAt now: Date) {
        let outcome = turns.apply(reported, observedAt: now)
        turnsChanged(outcome.change)
        let snapshot = outcome.snapshot
        let activity = ConversationActivity(snapshot: snapshot, harnesses: switchDirectory.switchedCoverageHarnesses)
        if conversationActivity != activity { conversationActivity = activity }
        turnStops.reopen(
            stillRunning: Set(snapshot.activeTurns.map { RunningTurn(threadID: $0.threadId, turnID: $0.turnId) }),
            requestedAt: now
        )

        // If the daemon reports an active turn for the currently open session, try to attach so
        // steering + live timelines work even if we missed earlier notifications.
        for entry in snapshot.activeTurns {
            guard isShown(entry.threadId), let active = turns.turn(forThread: entry.threadId) else { continue }
            synchronizeConversationActivity()
            if switchDirectory.replaysFromGatewayHistory(threadID: entry.threadId) {
                if let startedAtSequence = entry.startedAtSequence {
                    replayActiveGatewayTurnNotificationsIfNeeded(active, afterSequence: startedAtSequence - 1, epoch: snapshot.epoch)
                }
            } else { observation.discoveredActiveThread(entry.threadId) }
        }

        // The registry sweeps every locally busy session, not just the ones with a
        // tracked active turn: a job that lost its turn (missed completion, a stream
        // that finished after a newer turn replaced the tracked one) would otherwise
        // keep the history row on "Working" until relaunch.
        for sessionDecision in outcome.decisions {
            let threadID = sessionDecision.threadID
            switch sessionDecision.decision {
            case .keepActive, .unknown:
                continue
            case .pending:
                scheduleActivityRead(after: TurnRegistry.confirmationWindow)
            case .retire(let jobIDs, let clearsActiveTurn):
                logger.notice(
                    "retiring gateway jobs confirmed inactive session=\(threadID) jobs=\(jobIDs.sorted().joined(separator: ",")) clearsActiveTurn=\(clearsActiveTurn)"
                )
                if isShown(threadID) { reconcileTranscriptAfterRetirement(sessionID: threadID) }
            }
        }

        synchronizeConversationActivity()
    }

    private func replayActiveGatewayTurnNotificationsIfNeeded(_ active: TrackedTurn, afterSequence: UInt64, epoch: String) {
        guard !isDispatchedTurnVisible(active.jobID) else { return }
        guard turns.claimReplay(jobID: active.jobID) else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.eventPump.replayThread(afterSequence: afterSequence, epoch: epoch, threadID: active.threadID, limit: 2_000)
            } catch {
                self.turns.releaseReplay(jobID: active.jobID)
                self.logger.notice("Failed to replay active gateway turn: \(String(describing: error))")
            }
        }
    }

    func replayOpenedGatewayTurn(threadID: String, owner: ConversationSession) async {
        do {
            let snapshot = try await gateway.readActiveTurns()
            guard !isRetired, !Task.isCancelled,
                  await conversations.existingSession(threadID: threadID) === owner else { return }
            guard !isRetired, !Task.isCancelled,
                  let turn = snapshot.activeTurns.first(where: { $0.threadId == threadID }),
                  let sequence = turn.startedAtSequence, sequence > 0 else { return }
            try await eventPump.replayThread(afterSequence: sequence - 1, epoch: snapshot.epoch, threadID: threadID, limit: 2_000)
        } catch {
            if !Task.isCancelled {
                logger.notice("Failed to replay opened gateway turn: \(String(describing: error))")
            }
        }
    }

    // MARK: - Gateway Notifications

    var acceptsConnectionReports: Bool { acceptsWork && !isInBackground }
    var acceptsGatewayEvents: Bool { acceptsWork }

    private var acceptsCurrentGatewayDelivery: Bool {
        acceptsWork && !Task.isCancelled && (GatewayEventPump.delivery?.isCurrent ?? true)
    }

    func gatewayActivityRefreshRequested() {
        startActivityRefresh()
    }

    func gatewayThreadClosed(_ threadID: String, receipt: GatewayWireReceipt?) {
        observation.threadClosed(threadID, receipt: receipt)
    }

    func gatewayConnectionChanged(_ link: GatewayEventPump.Link, connection: UUID?) async {
        if let connection {
            reconcileObservation(); observation.connected(connection)
            for screen in screens { screen.historyEdges.retryFailed() }
            ownedTasks.start(.historyRetry) { [weak self] in
                guard let self, self.acceptsWork else { return }
                await self.conversationList.refreshAfterReconnect(isDrawerOpen: self.isSceneActive && self.isHistoryDrawerOpen)
            }
            hostServices.registration.retry()
            directories.syncFavorites()
            hostServices.preferenceExchange.sync()
            onLiveActivityHint?()
            refreshQuestionScopes()
            startCodexModelRefresh()
            ownedTasks.start(.marksSync) { [weak self] in await self?.conversationList.syncMarks() }
            await refreshMetadataForCurrentConnection()
        }
        else {
            markActivityUnavailable()
            adoptProviderHealth(nil)
            antigravityStatus = nil
            onLiveActivityHint?()
            if link == .disconnected {
                recoverDispatchedTurnsAfterConnectionLoss()
                observation.disconnected()
                await questions.invalidate()
                questions.forgetCounts()
            }
        }
    }

    private func adoptProviderHealth(_ health: ProviderHealth?) {
        guard health != providerHealth else { return }
        providerHealth = health
        for screen in screens { screen.providerHealthChanged() }
    }

    func refreshAntigravityQuota(interactive: Bool) async throws -> AntigravityStatus {
        do {
            let status = try await gateway.refreshAntigravityQuota(interactive: interactive)
            adoptAntigravityStatus(status)
            return status
        } catch {
            if interactive && !Task.isCancelled { quotaRefreshError = error.localizedDescription }
            throw error
        }
    }

    private func adoptAntigravityStatus(_ status: AntigravityStatus) {
        guard status.replaces(antigravityStatus) else { return }
        quotaRefreshError = nil
        antigravityStatus = status
    }

    func gatewayConnectivityChanged(_ connectivity: GatewayConnectivity) async {
        guard connectivity != availability.connectivity else { return }
        let wasConnected = isGatewayConnected
        availability.connectivityChanged(connectivity, runningTasks: turns.trackedTurnCount)
        scheduleRouteMove()
        guard isGatewayConnected else {
            await visualStates.connectionLost()
            if wasConnected { hostServices.automations.connectivityChanged(false) }
            return
        }
        guard !wasConnected else { return }
        for screen in screens { screen.clearSendHeld() }
        for screen in presentingScreens { screen.refreshChangeSummary() }
        if hasConnectedGateway { onGatewayReconnect?() }
        hasConnectedGateway = true
        hostServices.automations.connectivityChanged(true)
        directories.connectionChanged()
        _ = try? await directories.resolveHomePath()
        availability.reported(internalBattery: directories.information?.internalBattery)
        await visualStates.connectionRestored()
        await refreshActiveConversationAfterDisconnectIfNeeded()
    }

    func connectNow(within limit: Duration) async throws {
        try await gateway.connectNow(within: limit)
    }

    func connectionFailureDetail() async -> String? {
        await gateway.connectionFailureDetail
    }

    func gatewayNetworkPathChanged() {
        scheduleRouteMove()
    }

    func reconcile(gap: ReplayProgress.Gap) async {
        guard acceptsWork else { return }
        startActivityRefresh()
        transcriptRecovery.invalidateForegroundRefresh()
        let resident = Set(await conversations.openThreadIDs())
        let affected: Set<String>
        switch gap {
        case .allThreads:
            conversationWarmer.clear()
            await historyService.invalidateAll()
            affected = resident.union(shownThreadIDs)
        case .threads(let threads):
            for threadID in threads {
                conversationWarmer.invalidate(threadID)
                await historyService.invalidate(threadID: threadID)
            }
            affected = resident.intersection(threads).union(shownThreadIDs.intersection(threads))
        }

        let shownAffected = shownThreadIDs.intersection(affected)
        if !shownAffected.isEmpty {
            for sessionID in shownAffected.sorted() { observation.retry(threadID: sessionID) }
            await questions.invalidate()
            refreshQuestionScopes()
        }
        for threadID in affected.sorted() {
            guard acceptsWork, !Task.isCancelled else { return }
            let session = await conversations.session(threadID: threadID)
            let read = await session.beginHistoryRead()
            do {
                let snapshot = try await historyService.refreshTail(threadID: threadID, base: read.base, bypassCache: true)
                guard acceptsWork, !Task.isCancelled else { return }
                if let screen = screenShowing(threadID) ?? primaryScreen {
                    await screen.applyConversationSnapshot(snapshot, read: read, from: session, source: "gap")
                } else {
                    _ = await session.merge(snapshot, read: read)
                }
            } catch {
                logger.notice("Failed to refresh conversation after notification gap thread=\(threadID): \(error.localizedDescription)")
            }
        }
        if !shownThreadIDs.isDisjoint(with: affected) {
            startActivityRefresh()
        }
    }

    /// Applies one routed gateway event to main-actor state. Filtering and
    /// payload decoding already happened off-main in `GatewayNotificationRouting`.
    /// Internal because the notification pump and the busy-state regression
    /// tests are its callers.
    func defersReplay(_ event: RoutedGatewayEvent) -> Bool {
        switch event {
        // Historical settings events are superseded by the current thread read.
        case .settings: true
        case .turnEvent(let turnEvent):
            isShown(turnEvent.threadID)
                && !switchDirectory.replaysFromGatewayHistory(threadID: turnEvent.threadID)
                && observation.state(of: turnEvent.threadID) != .detached
        default: false
        }
    }

    func apply(gatewayEvent event: RoutedGatewayEvent, replay: Bool = false) async {
        guard acceptsCurrentGatewayDelivery, !(replay && defersReplay(event)) else { return }
        if isSceneActive, isHistoryDrawerOpen { conversationList.refresh(after: event) }
        switch event {
        case .threadChanged:
            break
        case .activity(let snapshot):
            applyActivity(snapshot, observedAt: .now)
        case .fleetLiveActivity:
            onLiveActivityHint?()
        case .warning(let warning):
            if warning.kind == .contextCompaction {
                if let threadID = warning.threadId {
                    screenShowing(threadID)?.present(.conversation(warning.message))
                }
            } else {
                gatewayWarning = warning
            }
            logger.error("\(warning.message)")
        case .providerHealth(let health):
            guard !replay else { return }
            adoptProviderHealth(health)
        case .antigravityStatus(let status):
            guard !replay else { return }
            adoptAntigravityStatus(status)
        case .conversationChanged(let header):
            acceptSwitchHeader(header, authoritative: true)
        case .settings(let notification, _):
            guard switchDirectory.switchedHeader(for: notification.threadId) == nil else { return }
            await metadataService.observeSettings(notification, observedAt: .now)
            guard !isRetired else { return }
            let reportedSpeed = notification.threadSettings.speedSelection
            let reportsTier = notification.threadSettings.reportsServiceTier
            let shown = screenShowing(notification.threadId)
            let previousSpeed = shown?.speedState ?? .readback(nil, remembered: nil)
            guard screens.allSatisfy({ $0.pendingSettings[notification.threadId] == nil }),
                  let model = modelCatalog.option(id: notification.threadSettings.model,
                                          provider: switchDirectory.nextProvider(threadID: notification.threadId),
                                          modelProvider: shown?.activeModelProvider,
                                          effort: notification.threadSettings.effort?.rawValue,
                                          reportedSpeed: reportsTier ? reportedSpeed
                                              : (shown?.selectedModel?.id == notification.threadSettings.model ? previousSpeed.selection : nil)) else { return }
            let reasoning = notification.threadSettings.effort.flatMap { ReasoningEffort(rawValue: $0.rawValue) }
                .map(ReasoningSelection.effort) ?? .automatic
            if let shown {
                shown.pickerSelection.observe(model: model, reasoning: reasoning,
                    speedState: reportsTier ? previousSpeed.observing(reportedSpeed) : previousSpeed)
                shown.refreshReasoningVisibility()
            }
            let voiceSettings = primaryScreen?.voiceConversationSettings
            let voiceSpeed = (voiceSettings?.threadId == notification.threadId ? voiceSettings?.speedState : nil)
                ?? previousSpeed
            realtimeVoice.applyConversationSettings(
                ConversationSettingsUpdate(threadID: notification.threadId, model: model,
                    reasoning: reasoning, speedState: reportsTier ? voiceSpeed.observing(reportedSpeed) : voiceSpeed),
                hostID: hostID)
        case .threadName(let notification):
            await conversationList.recordThreadName(threadID: notification.threadId, name: notification.threadName)
        case .queueChanged(let threadID):
            dispatcher.reconcileQueue(threadID: threadID)
        case .historyInvalidated(let threadID, let removed, _):
            if removed {
                switchDirectory.forget(threadID: threadID)
                await visualStates.forget(ConversationAddress(hostID: hostID, threadID: threadID))
            }
            let service = historyService
            await conversations.invalidate(threadID: threadID)
            conversationWarmer.invalidate(threadID)
            for screen in screens where screen.activeSessionID == threadID {
                screen.historyEdges.cancelReads()
            }
            ownedTasks.start(.historyInvalidation(threadID)) { [weak self] in
                await service.invalidate(threadID: threadID)
                guard let self, self.acceptsWork, !Task.isCancelled else { return }
                if removed {
                    await self.conversationList.forget(threadID)
                    guard self.acceptsWork, !Task.isCancelled else { return }
                    for screen in self.screens where screen.activeSessionID == threadID { screen.startNewConversation() }
                } else {
                    for screen in self.screens where screen.activeSessionID == threadID {
                        guard self.acceptsWork, !Task.isCancelled else { return }
                        await screen.openConversation(threadID: threadID).value
                    }
                }
            }
        case .archive(let threadID, true, _):
            await conversationList.forget(threadID)
            guard acceptsCurrentGatewayDelivery else { return }
            for screen in screens where screen.activeSessionID == threadID { screen.startNewConversation() }
        case .archive(_, false, _):
            break
        case .marks(let delta):
            conversationList.receiveMarks(delta)
        case .visualState(let change):
            let id = VisualID(conversation: ConversationAddress(hostID: hostID, threadID: change.threadId), title: change.title)
            await visualStates.changed(id, revision: change.revision)
        case .favorites(let favorites):
            directories.receiveFavorites(favorites)
        case .preferences(let preferences):
            hostServices.preferenceExchange.receive(preferences)
        case .tokenUsage(let notification, _):
            for screen in screens { screen.recordTokenUsage(notification.tokenUsage, threadID: notification.threadId) }
            await conversations.existingSession(threadID: notification.threadId)?
                .recordTokenUsage(turnID: notification.turnId, usage: notification.tokenUsage)
        case .turnEvent(let turnEvent):
            if turnEvent.isLifecycle {
                if !(await ingestSelectedLifecycle(turnEvent, replay: replay)) {
                    guard acceptsCurrentGatewayDelivery else { return }
                    await conversations.ingest(turnEvent, replay: replay)
                }
                guard acceptsCurrentGatewayDelivery else { return }
                await applyTurnLifecycle(turnEvent, replay: replay)
            } else {
                await conversations.ingest(turnEvent, replay: replay)
                if !replay, case .shellEdits = turnEvent.note.server {
                    refreshChangeSummaries(showing: turnEvent.threadID)
                }
            }
        }
    }

    private func ingestSelectedLifecycle(_ event: TurnScopedGatewayEvent, replay: Bool) async -> Bool {
        let address = ConversationAddress(hostID: hostID, threadID: event.threadID)
        guard let screen = screenShowing(address.threadID), screen.executionTarget == address.target else { return false }
        let isCurrent = {
            self.acceptsCurrentGatewayDelivery
                && self.screens.contains { $0 === screen && $0.executionTarget == address.target && $0.activeSessionID == address.threadID }
        }
        let conversationID = await sessionIndex.conversationID(for: address.threadID)
            ?? ChatMessage.deterministicID(for: address.threadID)
        guard isCurrent() else { return false }
        _ = await conversations.session(conversationID: conversationID, threadID: address.threadID)
        guard isCurrent() else { return false }
        await conversations.ingest(event, replay: replay)
        return true
    }

    private func applyTurnLifecycle(_ turnEvent: TurnScopedGatewayEvent, replay: Bool) async {
        guard acceptsCurrentGatewayDelivery else { return }
        applyTurnScopedGatewayEvent(turnEvent, replay: replay, feedback: feedbackForCurrentConversation())
        switch turnEvent.note.server {
        case .turnStarted, .turnCompleted: if !replay { rereadSwitchHeader(threadID: turnEvent.threadID) }
        default: break
        }
        if case .turnCompleted(let completion) = turnEvent.note.server, let completedAt = completion.completedAt,
           switchDirectory.switchedHeader(for: turnEvent.threadID) != nil || !turnEvent.threadID.hasPrefix("claude_") {
            await conversationList.recordTurnCompletion(threadID: turnEvent.threadID, completedAt: completedAt)
        }
    }

    private func applyTurnScopedGatewayEvent(_ event: TurnScopedGatewayEvent, replay: Bool,
                                            feedback: (HapticEvent) -> Void) {
        let note = event.note
        let method = event.method
        let threadID = event.threadID
        let turnID = event.turnID
        let jobID = event.jobID
        conversationWarmer.changed(threadID)
        // The three sites gated on this stay .debug, which on iOS is memory-only and never
        // reaches the host log copy. item/completed fires per timeline item while a turn
        // streams, and the gateway journal already records every one of these notifications
        // server-side with its full payload.
        let shouldLogNotification = method == "turn/started"
            || method == "turn/completed"
            || method == "item/completed"
        if shouldLogNotification {
            debugLogger.debug(
                "gateway note method=\(method, privacy: .public) thread=\(threadID, privacy: .public) turn=\(turnID, privacy: .public) active=\((self.primaryScreen?.activeSessionID ?? "nil"), privacy: .public) job=\(jobID, privacy: .public) dispatchedVisible=\(self.isDispatchedTurnVisible(jobID)) knownActive=\(self.turns.turn(forThread: threadID) != nil) summary=\(self.primaryScreen?.debugChatStateSummary() ?? "none", privacy: .public)"
            )
        }

        if case .turnCompleted(let completion) = note.server {
            reportTurnFeedback(threadID: threadID, turnID: turnID,
                               outcome: TaskOutcome(status: completion.status?.rawValue ?? "unknown"),
                               replay: replay, feedback: feedback)
        }

        // Ignore late/out-of-order events for turns we already marked completed.
        // Normalize because history uses "turn-1" while live notifications use "1".
        let normalizedTurnID = event.normalizedTurnID
        if turns.hasCompleted(threadID: threadID, turnID: normalizedTurnID) {
            debugLogger.debug(
                "ignoring late gateway event method=\(method, privacy: .public) thread=\(threadID, privacy: .public) turn=\(normalizedTurnID, privacy: .public)"
            )
            return
        }

        if case .agentMessage(let itemID, _, _, .async, let questions) = event.item,
           questions?.isEmpty == false {
            let occurrence = HapticOccurrence(hostID: hostID, kind: .question, id: threadID + "|" + itemID)
            // Consume replay/hidden occurrences too; a later completion must not replay attention.
            if haptics.consume(occurrence), !replay, isPresenting(threadID) { feedback(.warning) }
        }

        if method == "item/completed", !replay {
            switch event.item {
            case .fileChange, .commandExecution: refreshChangeSummaries(showing: threadID)
            default: break
            }
        }

        if method == "turn/completed" {
            turns.finishDispatched(jobID: jobID)
            handleGatewayTurnCompleted(
                threadID: threadID,
                turnID: turnID
            )
            return
        }

        // Any non-completion lifecycle event is evidence of an active turn.
        if case .adopted(let change) = turns.adopt(threadID: threadID, turnID: turnID) {
            turnsChanged(change)
            synchronizeConversationActivity()
        }
    }

    private func reportTurnFeedback(threadID: String, turnID: String, outcome: TaskOutcome,
                                    replay: Bool, feedback: (HapticEvent) -> Void) {
        guard outcome != .unknown else { return }
        let occurrence = HapticOccurrence(hostID: hostID, kind: .turn,
                                          id: threadID + "|" + normalizeGatewayTurnID(turnID))
        guard haptics.consume(occurrence), !replay, isPresenting(threadID),
              let event = outcome.haptic else { return }
        feedback(event)
    }

    private func recoverDispatchedTurnsAfterConnectionLoss() {
        let recovering = Set(turns.dispatchedTurns.map(\.threadID)).union(shownThreadIDs)
        for sessionID in recovering {
            guard let turn = turns.turn(forThread: sessionID) else { continue }
            transcriptRecovery.mark(sessionID: turn.threadID, turnID: turn.turnID)
            logger.notice(
                "gateway turn lost connection; scheduling disconnect transcript refresh thread=\(turn.threadID) turn=\(self.normalizeGatewayTurnID(turn.turnID))"
            )
            Task { [self] in
                try? await Task.sleep(for: .milliseconds(450))
                await refreshTranscriptAfterDisconnectIfNeeded(sessionID: sessionID)
            }
        }
    }

    func reconcileInputDelivery(threadID: String) async {
        guard acceptsWork else { return }
        await transcriptRecovery.reconcileInputDelivery(sessionID: threadID)
    }

    func readHistory(ofCreatedThread threadID: String) {
        guard acceptsWork else { return }
        ownedTasks.start(.createdThreadHistory(threadID)) { [weak self] in
            _ = await self?.transcriptRecovery.reconcile(sessionID: threadID, source: "created-thread")
        }
    }

    private func handleGatewayTurnCompleted(
        threadID: String,
        turnID: String
    ) {
        guard let completed = turns.complete(threadID: threadID, turnID: turnID) else {
            debugLogger.debug(
                "ignoring repeated gateway turn completion thread=\(threadID, privacy: .public) turn=\(self.normalizeGatewayTurnID(turnID), privacy: .public)"
            )
            return
        }
        turnsChanged(completed.change)
        dispatcher.turnCompleted(threadID: threadID, turnID: turnID)

        logger.info(
            "gateway turn completed thread=\(completed.threadID) turn=\(completed.normalizedTurnID) job=\(completed.jobID) active=\((self.primaryScreen?.activeSessionID ?? "nil")) summary=\(self.primaryScreen?.debugChatStateSummary() ?? "none")"
        )

        synchronizeConversationActivity()
        refreshChangeSummaries(showing: completed.threadID)

        if isShown(completed.threadID),
           transcriptRecovery.awaitsCompletion(ofNormalizedTurn: completed.normalizedTurnID, sessionID: completed.threadID) {
            Task { [weak self] in
                await self?.refreshTranscriptAfterDisconnectIfNeeded(sessionID: completed.threadID)
            }
        }

        // User-facing alerts come only from broker delivery. Producing another
        // banner here races APNs, delayed pushes and reconnect replay.
    }

    private func normalizeGatewayTurnID(_ raw: String) -> String {
        GatewayNotificationRouting.normalizeTurnID(raw)
    }

    func isVisibleConversation(_ conversationID: UUID, sessionID: String? = nil) -> Bool {
        // A retired model has no visible conversation: its late arrivals must not
        // publish anything.
        guard acceptsWork else { return false }
        return screens.contains { screen in
            screen.currentConversationID == conversationID && (sessionID == nil || screen.activeSessionID == sessionID)
        }
    }

    private func isDispatchedTurnVisible(_ jobID: String) -> Bool {
        guard let turn = turns.dispatchedTurn(id: jobID) else { return false }
        return isVisibleConversation(turn.conversationID, sessionID: turn.threadID)
    }

    func activeSessionChanged(to threadID: String?) {
        synchronizeHeaderProtection()
        if threadID == nil { reconcileObservation() }
        notifyActiveSessionChange()
    }

    func recordPresented(_ snapshot: ConversationSnapshot, session: ConversationSession) {
        recentConversations.record(snapshot, session: session)
        questions.record(snapshot)
    }

    func recentPresentation(threadID: String) -> RecentConversationCache.Presentation? {
        recentConversations.presentation(threadID: threadID)
    }

    func presentationChanged() {
        reconcileObservation()
    }

    func questionScopesChanged() {
        requestAddedQuestionScopes()
    }

    func markCompletionSeen(threadID: String, completedAt: Int64) {
        guard !PerfBuild.isHarness else { return }
        conversationList.markSeen(threadID: threadID, completedAt: completedAt)
    }

    /// Let the workspace dismiss a banner when its exact conversation is opened.
    private func notifyActiveSessionChange() {
        guard isVisible else { return }
        onActiveSessionChange?(self)
    }

    var sendsDictationAudio: Bool { chatDefaults.bool(forKey: TranscriptionSettings.sendAudioKey) }

    func dictationFailed(_ message: String) {
        voiceError = message
    }

    // MARK: - Internals: Gateway Turn

    func threadStarted(_ thread: CodexAppServerV2.Thread, session: ConversationSession, settingsRevision: UInt64,
                       requestedServiceTier: CodexAppServerV2.ServiceTierOverride?, admittedSettings: TurnDispatcher.Settings? = nil) async {
        if let owner = screens.first(where: { $0.selectedConversation === session }) {
            if owner.activeSessionID == nil { owner.setActiveSessionID(thread.id) }
            owner.adoptModelProvider(thread.modelProvider, threadID: thread.id)
            if let admittedSettings {
                owner.adoptAdmission(admittedSettings, threadID: thread.id)
            } else if let header = thread.rcConversation, header.switched {
                owner.adoptSwitchHeader(header)
            } else {
                owner.adoptReportedModel(thread.model, threadID: thread.id, selectionRevision: settingsRevision)
            }
            if requestedServiceTier == nil {
                owner.acceptThreadTierReadback(thread.extra, threadID: thread.id, selectionRevision: settingsRevision)
            }
        }
        await conversationList.record(ConversationHeader.prepare(thread))
        if switchDirectory.header(for: thread.id) == nil { readSwitchHeader(threadID: thread.id) }
    }

    /// Retires exactly one gateway job: used by stale-steer recovery and poll
    /// reconciliation, neither of which may erase a
    /// *different* turn's runtime authority. The active-turn entry is cleared
    /// only while it still is this job, and the turn is tombstoned so a replayed
    /// or late notification cannot re-register what we just retired.
    func retireGatewayJob(
        threadID: String,
        turnID: String?,
        jobID: String
    ) {
        turnsChanged(turns.retire(jobID: jobID, threadID: threadID, turnID: turnID))
        // Clears the busy row and stops any timeline segment showing "running".
        // Draining the queued-message backlog stays with the callers that own a
        // dispatch point, so retirement cannot race a caller's own send.
        synchronizeConversationActivity()
    }

    // MARK: - Task Completion Notifications

    /// A read-only preparation step: the workspace owns notification and launch
    /// navigation and checks that nothing superseded it before committing the
    /// returned exact thread.
    func conversationHeader(threadID: String) async throws -> ConversationHeader {
        if let known = await conversationList.knownThread(id: threadID) { return known }
        return try await historyService.readHeader(threadID: threadID)
    }

    // MARK: - Disconnect Recovery

    func reconciliationKey(sessionID: String) -> TranscriptRecovery.ReconciliationKey {
        TranscriptRecovery.ReconciliationKey(
            sessionID: sessionID, identity: (screenShowing(sessionID) ?? primaryScreen)?.transcriptIdentity ?? "", scenePhase: lifecycle.generation,
            observation: conversationWarmer.observation(threadID: sessionID, revision: 0))
    }

    func applyReconciledHistory(sessionID: String, source: String) async throws {
        #if os(macOS) && RC_PERF_HARNESS
        if switchFixtures[sessionID] != nil { return }
        #endif
        guard let shown = screenShowing(sessionID) ?? primaryScreen else { throw CancellationError() }
        let identity = shown.transcriptIdentity
        let session = await conversations.session(threadID: sessionID)
        let read = await session.beginHistoryRead()
        let snapshot = try await historyService.refreshTail(threadID: sessionID, base: read.base, bypassCache: true)
        try Task.checkCancellation()
        guard shown.transcriptIdentity == identity, acceptsWork else { throw CancellationError() }
        await shown.applyConversationSnapshot(snapshot, read: read, from: session, source: source)
    }

    func applyInputDeliveryEvidence(sessionID: String) async throws {
        let session = await conversations.session(threadID: sessionID)
        let header = try await historyService.readHeader(threadID: sessionID)
        let snapshot = try await historyService.openTail(header: header, base: nil,
            priority: .reconciliation, bypassCache: true)
        try Task.checkCancellation()
        guard acceptsWork else { throw CancellationError() }
        await session.reconcileDeliveryEvidence(snapshot)
    }

    func trackedTurnID(forThread threadID: String) -> String? {
        turns.turn(forThread: threadID)?.turnID
    }

    private func refreshActiveConversationAfterDisconnectIfNeeded() async {
        for sessionID in shownThreadIDs.sorted() {
            await refreshTranscriptAfterDisconnectIfNeeded(sessionID: sessionID)
        }
    }

    /// Transcript reconciliation on every foreground return, for remote changes made while the app
    /// was backgrounded. It shares one read with a reconnect refresh in the same foreground pass, and
    /// reuses it until a notification, gap or transcript switch ends that read's coverage.
    private func refreshTranscriptOnForegroundIfNeeded() async {
        for screen in presentingScreens {
            guard screen.historyEdges.isIdle, screen.loadingTranscriptID == nil, let sessionID = screen.activeSessionID else { continue }
            await transcriptRecovery.refreshOnForeground(sessionID: sessionID) { screen.activeSessionID == sessionID }
        }
    }

    private func refreshTranscriptAfterDisconnectIfNeeded(sessionID: String) async {
        guard screens.allSatisfy({ $0.loadingTranscriptID == nil }) else { return }
        await transcriptRecovery.recoverAfterDisconnect(sessionID: sessionID)
    }

    private func reconcileTranscriptAfterRetirement(sessionID: String) {
        transcriptRecovery.forget(sessionID: sessionID)
        Task { [weak self] in _ = await self?.transcriptRecovery.reconcile(sessionID: sessionID, source: "retire") }
    }

    // MARK: - Helpers

    func refreshCodexModels() async {
        startCodexModelRefresh()
        await ownedTasks.value(.codexModelRefresh)
    }

    func restoreCachedCodexModels() async {
        await ownedTasks.value(.codexModelCacheLoad)
    }

    private func startCodexModelCacheLoad() {
        let codexModels = codexModels
        ownedTasks.start(.codexModelCacheLoad) { [weak self] in
            await codexModels.restoreCachedCatalog()
            guard !Task.isCancelled, let self, !self.isRetired else { return }
            self.applyRefreshedModelCatalog()
        }
    }

    private func startCodexModelRefresh() {
        let codexModels = codexModels
        guard acceptsWork, !ownedTasks.isRunning(.codexModelRefresh) else { return }
        ownedTasks.start(.codexModelRefresh) { [weak self] in
            await self?.restoreCachedCodexModels()
            guard !Task.isCancelled else { return }
            await codexModels.refresh()
            guard !Task.isCancelled, let self, self.acceptsWork else { return }
            self.applyRefreshedModelCatalog()
        }
    }

    private func applyRefreshedModelCatalog() {
        for screen in screens {
            let model = screen.selectedModel
            let provider = model?.modelProvider == nil ? model?.provider ?? .codex : .codex
            screen.applyModelCatalog(for: provider, visibilityBefore: modelPickerPreferences.modelVisibility(for: provider))
        }
    }

    func applyModelPickerPreferences(for provider: AgentProvider, previousModelVisibility: ModelVisibility) {
        guard acceptsWork else { return }
        if previousModelVisibility != modelPickerPreferences.modelVisibility(for: provider) {
            for screen in screens { screen.applyModelCatalog(for: provider, visibilityBefore: previousModelVisibility) }
        }
        for screen in screens { screen.refreshReasoningVisibility() }
    }

    func retryMetadataSynchronization() {
        guard acceptsWork, !ownedTasks.isRunning(.metadataAction) else { return }
        ownedTasks.start(.metadataAction) { [weak self] in
            guard let self else { return }
            await metadataService.sync()
        }
    }

    func resolveMetadataConflict(threadID: String, keepLocal: Bool) {
        guard acceptsWork, !ownedTasks.isRunning(.metadataAction) else { return }
        isResolvingMetadata = true
        ownedTasks.start(.metadataAction) { [weak self] in
            guard let self else { return }
            defer { isResolvingMetadata = false }
            await metadataService.resolveConflict(sessionID: threadID, keepLocal: keepLocal)
            if keepLocal { await metadataService.flushPendingChanges() }
            else { await metadataService.sync() }
            guard acceptsWork, !Task.isCancelled, !keepLocal,
                  let shown = screenShowing(threadID), let thread = shown.activeConversation else { return }
            let saved = await metadataService.metadata(for: threadID)
            guard acceptsWork, shown.activeSessionID == threadID else { return }
            if let header = switchDirectory.header(for: threadID) {
                shown.adoptSwitchHeader(header)
            } else {
                shown.restorePicker(from: thread, saved: saved)
            }
            shown.refreshReasoningVisibility()
        }
    }

    private static func makeGatewayClient(for host: GatewayHostConfiguration, routes: GatewayRoutes, deviceTools: DeviceToolHost?,
                                          browserDictation: BrowserDictationConnection?,
                                          holdsConnection: @escaping @Sendable @MainActor () -> Bool = { false }) -> GatewayClient {
        do {
            return try GatewayClient(host: host, routes: routes, deviceTools: deviceTools, browserDictation: browserDictation,
                                     holdsConnection: holdsConnection)
        } catch {
            preconditionFailure(error.localizedDescription)
        }
    }

}

#if RC_PERF_HARNESS
extension ChatTargetModel {
    func performanceReplayConnect() async throws {
        try await gateway.connectIfNeeded()
    }
}
#endif
