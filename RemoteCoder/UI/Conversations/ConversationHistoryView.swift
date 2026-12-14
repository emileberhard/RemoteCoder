import Foundation
import SwiftUI

/// One drawer listing every configured gateway's conversations.
///
/// Rows are addressed by host and thread, so two gateways exposing the same
/// thread id stay two separate rows with their own pins and selection.
struct ConversationHistoryView: View {
    var workspace: ChatWorkspaceModel
    let window: ChatWindowModel
    let presentation: DrawerPresentation
    let isVisible: Bool
    @Binding var layout: ConversationDrawerLayout?
    @Binding var notice: DrawerNotice?

    @State private var movingAgent: ConversationAddress?
    @State private var providerConversation: ConversationSidebarRow?
    @State private var sidebar: ConversationSidebarSnapshot?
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
    @State private var capturedWindowActivation: Int?
    @Environment(\.scenePhase) private var scenePhase
    @State private var visibility = SurfaceVisibilityState(isVisible: false)

    let onSelect: (ConversationAddress, HapticEvent?) -> ChatWorkspaceModel.ConversationSwitchOutcome
    let onSelectSearch: (ConversationSearchRow) -> ChatWorkspaceModel.ConversationSwitchOutcome
    let onAskSearch: () -> Void
    let onOpenDraft: (UnsentDraftAddress) -> Void
    let onStartNew: (UUID) -> Void
    let onShowSettings: () -> Void
    let onFork: (ConversationAddress) -> Void
    let onFocusComposer: () -> Void

    var body: some View {
        historyList
            .sheet(item: $movingAgent) {
                AgentPlacementPicker(agent: $0, workspace: workspace)
                    .chatPresentationDiagnostics("sheet-move-agent")
            }
            .sheet(item: $providerConversation) { row in
                ConversationProviderPicker(address: row.address, directory: workspace.accountDirectory.router) { route in
                    try await workspace.setConversationProvider(route, for: row.address)
                }
            }
            .task(id: Arrangement(isVisible: isVisible, windowActivations: windowActivations)) {
                if isVisible { await workspace.accountDirectory.router.refreshConversationProviders() }
            }
            .safeAreaInset(edge: .top) {
                if isVisible {
                    VStack(spacing: 2) {
                        ForEach(workspace.models, id: \.hostID) { HostAvailabilityLines(target: $0, lines: \.strip) }
                    }
                    .padding(.horizontal)
                }
            }
            .chatRenamePrompt($renamingChat, workspace: workspace)
            .modifier(WindowActivations(count: $windowActivations))
            .task(id: Arrangement(isVisible: isVisible, windowActivations: windowActivations)) {
                guard isVisible else { capturedWindowActivation = nil; return }
                let activation = windowActivations
                pending = nil
                isInteracting = false
                for await arranged in Observations({ @MainActor [workspace, window] in
                    let current = capturedWindowActivation == activation ? layout : nil
                    return workspace.arrangeSidebar(by: current, at: .now, in: window)
                }) {
                    guard !Task.isCancelled else { return }
                    if capturedWindowActivation != activation { capturedWindowActivation = activation }
                    if arranged.admittedLayout != layout { layout = arranged.admittedLayout }
                    receive(arranged.snapshot)
                }
            }
            .task(id: canSearch) {
                guard canSearch else { window.search.suspend(); return }
                window.search.resume()
                for await _ in Observations({ @MainActor [workspace] in workspace.conversationSearchRoutes }) {
                    guard !Task.isCancelled else { return }
                    window.search.routingChanged()
                }
            }
            .task(id: notice) {
                guard notice != nil else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                notice = nil
            }
            .task(id: undo) {
                guard undo != nil else { return }
                do { try await Task.sleep(for: DrawerUndo.lifetime) } catch { return }
                undo = nil
            }
            .task {
                for await restsClosed in Observations({ @MainActor [presentation] in presentation.isSettledClosed })
                where restsClosed {
                    prepareForOpening()
                }
            }
            .onChange(of: isVisible, initial: true) { _, visible in visibility.isVisible = visible }
            .environment(\.surfaceVisibility, SurfaceVisibility(visibility))
    }

    private var canSearch: Bool {
        isVisible && scenePhase != .background
    }

    private func prepareForOpening() {
        window.collapseDrawerReveals()
        pending = nil
        isInteracting = false
        apply(workspace.sidebarSnapshot(arrangedBy: .live(at: .now), in: window), animated: false)
    }

    private var historyList: some View {
        #if os(macOS)
        ConversationHistoryList(workspace: workspace, window: window, snapshot: presented, notice: notice, undo: undo,
                                actions: actions, onUndo: performUndo, onInteractionChanged: interactionChanged)
        #else
        ConversationHistoryList(workspace: workspace, window: window, snapshot: presented, notice: notice, undo: undo,
                                actions: actions, onUndo: performUndo, risingRowIDs: rising, onInteractionChanged: interactionChanged)
            .equatable()
        #endif
    }

    private func receive(_ snapshot: ConversationSidebarSnapshot) {
        guard snapshot != sidebar else { pending = nil; return }
        if isInteracting, let sidebar, sidebar.items.map(\.id) != snapshot.items.map(\.id) {
            pending = snapshot
            apply(snapshot.heldInLayout(of: sidebar), animated: true)
        } else {
            pending = nil
            apply(snapshot, animated: true)
        }
    }

    private func interactionChanged(_ interacting: Bool) {
        isInteracting = interacting
        guard !interacting, let pending else { return }
        self.pending = nil
        apply(pending, animated: true)
    }

    private func apply(_ snapshot: ConversationSidebarSnapshot, animated: Bool) {
        guard snapshot != sidebar else { return }
        #if os(macOS)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { sidebar = snapshot }
        #else
        let previous = sidebar?.items ?? []
        let changesOrder = previous.map(\.id) != snapshot.items.map(\.id)
        guard animated, changesOrder, sidebar != nil, !reduceMotion else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if changesOrder {
                    animationID = UUID()
                    rising = []
                }
                sidebar = snapshot
            }
            return
        }
        let id = UUID()
        animationID = id
        withAnimation(.smooth(duration: 0.35)) {
            rising = ConversationSidebarItem.risingRowIDs(from: previous, to: snapshot.items)
            sidebar = snapshot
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
        sidebar ?? (isVisible ? workspace.sidebarSnapshot(arrangedBy: .live(at: .now), in: window) : nil)
    }

    private var actions: ConversationHistoryActions {
        ConversationHistoryActions(
            select: onSelect, openSearch: onSelectSearch, askSearch: onAskSearch,
            pin: pin,
            rename: { renamingChat = ChatRenameRequest(address: $0.address, title: $0.title) },
            regenerateName: { address in
                HapticService.shared.play(.commit)
                workspace.regenerateTitle(at: address) { message in
                    notice = DrawerNotice(message: message)
                }
            },
            unpin: { address in
                rearrange {
                    workspace.unpin(address)
                    HapticService.shared.play(.toggleOff)
                }
            },
            fork: onFork,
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
            openDraft: onOpenDraft,
            discardDraft: discardDraft,
            startNew: onStartNew,
            showSettings: onShowSettings,
            focusComposer: onFocusComposer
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
            notice = refusal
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
            if reopens { onOpenDraft(address) }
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
        if let layout { receive(workspace.sidebarSnapshot(arrangedBy: layout, in: window)) }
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
