import Foundation
import Observation
import OSLog

@MainActor
@Observable
final class ChatWindowModel {
    let id: UUID
    let isPrimary: Bool
    private(set) var selectedTarget: ExecutionTarget?
    private(set) var isAttached = false
    @ObservationIgnored private(set) var attachmentGeneration = UUID()
    private(set) var isVisible = true
    private(set) var isHistoryDrawerOpen = false
    var showsHistoryDrawer: Bool { isHistoryDrawerOpen && isVisible }
    @ObservationIgnored private var historyDrawerOverlaysTranscript = true
    let search: ConversationSearchSession
    #if os(iOS)
    let drawer = DrawerPresentation(isOpen: false)
    let crossfade = TranscriptCrossfade()
    #else
    let drawer = DrawerPresentation(isOpen: true)
    #endif
    private(set) var revealedProjects: Set<String> = []
    private(set) var revealsAllDrafts = false
    private(set) var revealsAllAutomations = false
    private(set) var settledRowLimit = ConversationDrawerArrangement.initialSettledRowLimit
    private var screens: [ExecutionTarget: ChatScreenModel] = [:]
    @ObservationIgnored private let focusTasks = OwnedTasks<FocusTask>()
    @ObservationIgnored private let logger = AppLogger(category: "ChatWindow")
    #if RC_PERF_HARNESS
    @ObservationIgnored var performanceSidebar: PerformanceReplaySidebarControl?
    #endif

    enum Destination: Equatable {
        case conversation(ConversationAddress)
        case draft(UnsentDraftAddress)

        var address: ConversationAddress? {
            if case let .conversation(address) = self { return address }
            return nil
        }
    }

    private enum FocusTask: Hashable { case composer, opening }
    private var pending: (destination: Destination, generation: UUID)?
    @ObservationIgnored private var openingHeader: Task<Void, Never>?
    @ObservationIgnored private var focusOnArrival: (@MainActor () -> Void)?

    var navigationAddress: ConversationAddress? {
        if let pending { return pending.destination.address }
        return selectedScreen?.openAddress
    }

    func beginNavigation(_ destination: Destination?, generation: UUID) {
        cancelNavigation()
        cancelCurrentComposerFocus()
        #if os(macOS)
        if let destination { pending = (destination, generation) }
        #endif
    }

    private func cancelNavigation() {
        focusTasks.cancel(.opening)
        openingHeader = nil
        pending = nil
        focusOnArrival = nil
    }

    func supersedeNavigation(queued: Bool) {
        cancelCurrentComposerFocus()
        selectedScreen?.cancelPendingConversationOpen()
        if queued || openingHeader?.isCancelled == true { cancelNavigation() }
    }

    func finishNavigation(_ generation: UUID, opening: Task<Void, Never>?) {
        guard let pending, generation == pending.generation else { return }
        if let opening {
            openingHeader = opening
            focusTasks.start(.opening) { [weak self] in
                await opening.value
                guard !Task.isCancelled else { return }
                self?.finishNavigation(generation, opening: nil)
            }
            return
        }
        let focus = focusOnArrival
        let cancelled = Task.isCancelled || openingHeader?.isCancelled == true
        cancelNavigation()
        if !cancelled, let focus, isShowing(pending.destination), let selectedScreen {
            requestComposerFocus(for: selectedScreen, focus)
        }
    }

    func focusAfterOpening(_ destination: Destination, perform focus: @escaping @MainActor () -> Void) {
        if pending?.destination == destination {
            focusOnArrival = focus
        } else if pending == nil, isShowing(destination), let selectedScreen {
            requestComposerFocus(for: selectedScreen, focus)
        }
    }

    private func isShowing(_ destination: Destination) -> Bool {
        switch destination {
        case let .conversation(address): selectedScreen?.openAddress == address
        case let .draft(draft): selectedTarget == draft.target && selectedScreen?.shownNewChatDraft == draft.draftID
        }
    }

    var composerFocusCompletion: Task<Void, Never>? { focusTasks.task(.composer) }

    init(id: UUID, isPrimary: Bool, selectedTarget: ExecutionTarget?, search: ConversationSearchSession) {
        self.id = id
        self.isPrimary = isPrimary
        self.selectedTarget = selectedTarget
        self.search = search
    }

    var logID: String { String(id.uuidString.prefix(8)) }

    var selectedScreen: ChatScreenModel? {
        selectedTarget.flatMap { screens[$0] }
    }

    func screen(for target: ExecutionTarget) -> ChatScreenModel? {
        screens[target]
    }

    func install(_ screen: ChatScreenModel) {
        screens[screen.executionTarget] = screen
    }

    func removeScreen(for target: ExecutionTarget) {
        if selectedTarget == target { cancelComposerFocus() }
        if let screen = screens.removeValue(forKey: target) { screen.target.releaseScreen(screen) }
    }

    func removeAllScreens() -> [ChatScreenModel] {
        cancelComposerFocus()
        let removed = Array(screens.values)
        screens.removeAll()
        for screen in removed { screen.target.releaseScreen(screen) }
        return removed
    }

    func setVisible(_ visible: Bool) {
        if !visible { cancelComposerFocus() }
        if isVisible != visible { isVisible = visible }
    }

    func attach() {
        if !isAttached { attachmentGeneration = UUID() }
        isAttached = true
    }

    func detach() {
        cancelNavigation()
        cancelCurrentComposerFocus()
        search.cancel()
        for screen in screens.values { screen.cancelPendingConversationOpen() }
        isAttached = false
        attachmentGeneration = UUID()
    }

    func select(_ target: ExecutionTarget?) {
        guard selectedTarget != target else { return }
        cancelCurrentComposerFocus()
        logger.notice("window select id=\(self.logID) from=\(self.selectedTarget?.id ?? "none") to=\(target?.id ?? "none")")
        selectedTarget = target
        #if os(iOS)
        selectedScreen?.beginTranscriptVisit()
        #endif
    }

    func requestComposerFocus(for screen: ChatScreenModel, _ focus: @escaping @MainActor () -> Void) {
        let transcriptIdentity = screen.transcriptIdentity
        focusTasks.start(.composer) { [weak self, weak screen] in
            #if os(macOS)
            for await waiting in Observations({ @MainActor [weak screen] in
                guard let screen, screen.transcriptIdentity == transcriptIdentity, screen.acceptsConversationInput else { return false }
                return screen.composerDocument == nil && screen.draftErrorMessage == nil
            }) where !waiting { break }
            guard screen?.acceptsConversationInput == true, screen?.composerDocument != nil else { return }
            #else
            do { try await Task.sleep(for: .milliseconds(180)) }
            catch { return }
            #endif
            guard !Task.isCancelled, let self, let screen, !screen.isRetired, self.isAttached, self.isVisible,
                  self.selectedScreen === screen, screen.transcriptIdentity == transcriptIdentity else { return }
            focus()
        }
    }

    func cancelComposerFocus() {
        focusOnArrival = nil
        cancelCurrentComposerFocus()
    }

    private func cancelCurrentComposerFocus() {
        focusTasks.cancel(.composer)
    }

    func setHistoryDrawerOpen(_ isOpen: Bool, overlaysTranscript: Bool) {
        historyDrawerOverlaysTranscript = overlaysTranscript
        isHistoryDrawerOpen = isOpen
    }

    func collapseDrawerReveals() {
        revealedProjects = []
        revealsAllDrafts = false
        revealsAllAutomations = false
        settledRowLimit = ConversationDrawerArrangement.initialSettledRowLimit
    }

    func reveal(project key: String) {
        revealedProjects.insert(key)
    }

    func revealAllDrafts() {
        revealsAllDrafts = true
    }

    func revealAllAutomations() {
        revealsAllAutomations = true
    }

    func revealMoreSettled() {
        settledRowLimit += ConversationDrawerArrangement.settledRowsRevealedPerStep
    }

    func setPresentation(presenting: Bool, isKey: Bool) {
        for (target, screen) in screens {
            let presented = presenting && target == selectedTarget
            screen.setPresentation(TargetPresentation(presented: presented, key: presented && isKey,
                drawerOpen: showsHistoryDrawer, drawerOverlaysTranscript: historyDrawerOverlaysTranscript))
        }
    }
}
