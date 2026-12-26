import Foundation
import SwiftUI

/// One drawer listing every configured gateway's conversations.
///
/// Rows are addressed by host and thread, so two gateways exposing the same
/// thread id stay two separate rows with their own pins and selection.
struct ConversationHistoryView: View {
    var workspace: ChatWorkspaceModel
    let window: ChatWindowModel
    let cover: HistoryCover
    let isUncovered: Bool
    let history: DrawerHistory

    @State private var movingAgent: ConversationAddress?
    @State private var providerConversation: ConversationSidebarRow?
    #if os(iOS)
    @State private var rising: Set<String> = []
    @State private var animationID = UUID()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif
    @State private var pending: ConversationSidebarSnapshot?
    @State private var isInteracting = false
    @State private var undo: DrawerUndo?
    @State private var renamingChat: ChatRenameRequest?
    @State private var windowActivations = 0
    @Environment(\.scenePhase) private var scenePhase
    @State private var visibility = SurfaceVisibilityState(isVisible: false)

    let screenActions: ChatScreenActions

    var body: some View {
        historyList
            .sheet(item: $movingAgent) {
                AgentPlacementPicker(agent: $0, workspace: workspace)
                    .chatPresentationDiagnostics("sheet-move-agent")
            }
            .sheet(item: $providerConversation) { row in
                ConversationProviderPicker(address: row.address, provider: row.provider, directory: workspace.accountDirectory.router) { route in
                    try await workspace.setConversationProvider(route, for: row.address)
                }
            }
            .task(id: Arrangement(isVisible: isVisible, windowActivations: windowActivations)) {
                if isVisible { await workspace.accountDirectory.router.refreshConversationProviders() }
            }
            .safeAreaInset(edge: .top) {
                DrawerHostLines(workspace: workspace, drawer: cover.drawer, isUncovered: isUncovered)
            }
            .chatRenamePrompt($renamingChat, workspace: workspace)
            .modifier(WindowActivations(count: $windowActivations))
            .task(id: Arrangement(isVisible: isArranging, windowActivations: windowActivations)) {
                history.layout = nil
                pending = nil
                isInteracting = false
                guard isArranging else { return }
                for await arranged in Observations({ @MainActor [workspace, window, history] in
                    workspace.arrangeSidebar(by: history.layout, at: .now, in: window)
                }) {
                    guard !Task.isCancelled else { return }
                    let isOpening = history.layout == nil
                    history.layout = arranged.admittedLayout
                    receive(arranged.snapshot, animated: !isOpening)
                }
            }
            #if os(macOS)
            .onChange(of: history.isNavigating) { flushPending() }
            .onDisappear { history.endNavigation() }
            #endif
            .task(id: canSearch) {
                guard canSearch else { window.search.suspend(); return }
                window.search.resume()
                for await _ in Observations({ @MainActor [workspace] in workspace.conversationSearchRoutes }) {
                    guard !Task.isCancelled else { return }
                    window.search.routingChanged()
                }
            }
            .task(id: history.notice) {
                guard history.notice != nil else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                history.notice = nil
            }
            .task(id: undo) {
                guard undo != nil else { return }
                do { try await Task.sleep(for: DrawerUndo.lifetime) } catch { return }
                undo = nil
            }
            .task {
                for await _ in Observations({ @MainActor [workspace, drawer = cover.drawer] in
                    (drawer.isSettledClosed, workspace.models.map(\.conversationList.isRestoring))
                }) where !cover.drawer.isOpen {
                    if !cover.drawer.isSettledClosed {
                        guard await dragOutlastsSwipe() else { continue }
                    }
                    await prepareForOpening()
                }
            }
            .onChange(of: isVisible, initial: true) { _, visible in visibility.isVisible = visible }
            .environment(\.surfaceVisibility, SurfaceVisibility(visibility))
    }

    private var isVisible: Bool { isUncovered && cover.showsHistory }
    private var isArranging: Bool { isUncovered && cover.drawer.isOpen }

    private var canSearch: Bool {
        isVisible && scenePhase != .background
    }

    private func dragOutlastsSwipe() async -> Bool {
        do { try await Task.sleep(for: .milliseconds(120)) } catch { return false }
        return !cover.drawer.isOpen && !cover.drawer.isSettledClosed
    }

    private func prepareForOpening() async {
        window.collapseDrawerReveals()
        pending = nil
        isInteracting = false
        let prepared = await workspace.preparedSidebarSnapshot(in: window)
        guard !cover.drawer.isOpen else { return }
        apply(prepared, animated: false)
    }

    private var historyList: some View {
        #if os(macOS)
        ConversationHistoryList(workspace: workspace, window: window, snapshot: presented, notice: history.notice, undo: undo,
                                actions: actions, onUndo: performUndo, onInteractionChanged: interactionChanged,
                                history: history)
            .equatable()
        #else
        ConversationHistoryList(workspace: workspace, window: window, snapshot: presented, notice: history.notice, undo: undo,
                                actions: actions, onUndo: performUndo, risingRowIDs: rising, onInteractionChanged: interactionChanged)
            .equatable()
        #endif
    }

    private func receive(_ snapshot: ConversationSidebarSnapshot, animated: Bool = true) {
        guard snapshot != history.snapshot else { pending = nil; return }
        if holdsOrder, let sidebar = history.snapshot, sidebar.items.map(\.id) != snapshot.items.map(\.id) {
            pending = snapshot
            apply(snapshot.heldInLayout(of: sidebar), animated: true)
        } else {
            pending = nil
            apply(snapshot, animated: animated)
        }
    }

    private var holdsOrder: Bool {
        #if os(macOS)
        isInteracting || history.isNavigating
        #else
        isInteracting
        #endif
    }

    private func interactionChanged(_ interacting: Bool) {
        isInteracting = interacting
        flushPending()
    }

    private func flushPending() {
        guard !holdsOrder, let pending else { return }
        self.pending = nil
        apply(pending, animated: true)
    }

    private func apply(_ snapshot: ConversationSidebarSnapshot, animated: Bool) {
        guard snapshot != history.snapshot else { return }
        #if os(macOS)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { history.snapshot = snapshot }
        #else
        let previous = history.snapshot?.items ?? []
        let changesOrder = previous.map(\.id) != snapshot.items.map(\.id)
        guard animated, changesOrder, history.snapshot != nil, !reduceMotion else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if changesOrder {
                    animationID = UUID()
                    rising = []
                }
                history.snapshot = snapshot
            }
            return
        }
        let id = UUID()
        animationID = id
        withAnimation(AppControlMotion.move) {
            rising = ConversationSidebarItem.risingRowIDs(from: previous, to: snapshot.items)
            history.snapshot = snapshot
        } completion: {
            guard animationID == id else { return }
            rising = []
        }
        #endif
    }

    private struct Arrangement: Equatable {
        let isVisible: Bool
        let windowActivations: Int
    }

    private var presented: ConversationSidebarSnapshot? {
        history.snapshot ?? (isArranging ? workspace.sidebarSnapshot(arrangedBy: .live(at: .now), in: window) : nil)
    }

    private var actions: ConversationHistoryActions {
        ConversationHistoryActions(
            select: screenActions.selectConversation, openSearch: screenActions.selectSearchResult, askSearch: screenActions.askSearch,
            pin: pin,
            rename: { renamingChat = ChatRenameRequest(address: $0.address, title: $0.title) },
            regenerateName: { address in
                HapticService.shared.play(.commit)
                workspace.regenerateTitle(at: address) { message in
                    history.notice = DrawerNotice(message: message)
                }
            },
            unpin: { address in
                rearrange {
                    workspace.unpin(address)
                    HapticService.shared.play(.toggleOff)
                }
            },
            fork: screenActions.forkConversation,
            moveUnder: { movingAgent = $0 },
            chooseInferenceProvider: { providerConversation = $0 },
            markRead: { addresses in
                workspace.markRead(addresses)
                HapticService.shared.play(.toggleOff)
            },
            markUnread: { address in
                workspace.markUnread(address)
                HapticService.shared.play(.toggleOn)
            },
            mute: { address in
                workspace.mute(address)
                HapticService.shared.play(.toggleOff)
            },
            unmute: { address in
                workspace.unmute(address)
                HapticService.shared.play(.toggleOn)
            },
            settle: settle,
            unsettle: unsettle,
            openDraft: screenActions.openDraft,
            discardDraft: discardDraft,
            startNew: screenActions.startNewChat,
            showSettings: screenActions.showSettings,
            focusComposer: screenActions.focusComposer
        )
    }

    private func settle(_ addresses: [ConversationAddress]) {
        var settled: [ExecutionTarget: [ConversationSettlementEdit]] = [:]
        rearrange { settled = workspace.settle(addresses) }
        guard let settledUndo = DrawerUndo(settled: settled) else { return }
        HapticService.shared.play(.commit)
        undo = settledUndo
    }

    private func unsettle(_ addresses: [ConversationAddress]) {
        rearrange { workspace.unsettle(addresses) }
        HapticService.shared.play(.commit)
    }

    private func discardDraft(_ address: UnsentDraftAddress) {
        switch workspace.discardUnsentDraft(address, undoWindow: DrawerUndo.lifetime + .seconds(1)) {
        case .discarded(let wasShown):
            HapticService.shared.play(.commit)
            undo = DrawerUndo(discardedDraft: address, reopens: wasShown)
        case .refusedWhileDictating:
            let refusal = DrawerNotice(message: "Finish dictating before discarding a draft.")
            history.notice = refusal
            HapticService.shared.play(.refused)
            AccessibilityNotification.Announcement(refusal.message).post()
        }
    }

    private func performUndo() {
        guard let undo else { return }
        self.undo = nil
        switch undo.action {
        case .settled(let settled): rearrange { workspace.undoSettle(settled) }
        case .discardedDraft(let address, let reopens):
            workspace.restoreUnsentDraft(address)
            if reopens { screenActions.openDraft(address) }
        }
        HapticService.shared.play(.commit)
    }
}

extension ConversationHistoryView {
    private func pin(_ row: ConversationSidebarRow) {
        rearrange { workspace.pin(row.address, displayedTitle: row.title) }
        HapticService.shared.play(.toggleOn)
    }

    private func rearrange(_ change: () -> Void) {
        change()
        #if os(macOS)
        pending = nil
        apply(workspace.sidebarSnapshot(arrangedBy: history.layout ?? .live(at: .now), in: window), animated: false)
        #else
        if let layout = history.layout { receive(workspace.sidebarSnapshot(arrangedBy: layout, in: window)) }
        #endif
    }
}

struct HostStatusText: View {
    let status: HostPresentation.DrawerStatus

    var body: some View {
        switch status {
        case .updating(let words):
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(verbatim: words)
            }
            .lineLimit(3)
            .foregroundStyle(.secondary)
        case .problem(let words):
            Text(verbatim: words)
                .lineLimit(3)
                .foregroundStyle(.orange)
        }
    }
}

@MainActor
@Observable
final class DrawerHistory {
    var snapshot: ConversationSidebarSnapshot?
    @ObservationIgnored var layout: ConversationDrawerLayout?
    var notice: DrawerNotice?

    func markAllRead(in workspace: ChatWorkspaceModel) {
        layout = nil
        workspace.markAllRead()
    }

    func navigationItems(in window: ChatWindowModel, workspace: ChatWorkspaceModel) -> [ConversationSidebarItem] {
        if window.drawer.isOpen, let snapshot { return snapshot.items }
        return workspace.sidebarSnapshot(arrangedBy: .live(at: .now), in: window).items
    }

    #if os(macOS)
    private(set) var isNavigating = false
    @ObservationIgnored private var pause: Task<Void, Never>?

    func pauseForNavigation() {
        pause?.cancel()
        isNavigating = true
        pause = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.endNavigation()
        }
    }

    func endNavigation() {
        pause?.cancel()
        pause = nil
        isNavigating = false
    }
    #endif
}

struct DrawerNotice: Equatable {
    let id = UUID()
    let message: String
}

struct DrawerUndo: Equatable {
    enum Action: Equatable {
        case settled([ExecutionTarget: [ConversationSettlementEdit]])
        case discardedDraft(UnsentDraftAddress, reopens: Bool)
    }

    static let lifetime = Duration.seconds(5)

    let id = UUID()
    let message: String
    let action: Action

    init?(settled: [ExecutionTarget: [ConversationSettlementEdit]]) {
        let count = settled.values.reduce(0) { $0 + $1.count }
        guard count > 0 else { return nil }
        message = count == 1 ? "Settled" : "Settled \(count) chats"
        action = .settled(settled)
    }

    init(discardedDraft address: UnsentDraftAddress, reopens: Bool) {
        message = "Draft discarded"
        action = .discardedDraft(address, reopens: reopens)
    }
}

private struct DrawerHostLines: View {
    let workspace: ChatWorkspaceModel
    let drawer: DrawerPresentation
    let isUncovered: Bool

    var body: some View {
        VStack(spacing: 2) {
            if isUncovered, !drawer.isSettledClosed {
                ForEach(workspace.models, id: \.hostID) { HostAvailabilityLines(target: $0, lines: \.strip) }
            }
        }
        .padding(.horizontal)
    }
}
