#if os(macOS)
import AppKit
import Combine
import SwiftUI

struct ConversationHistoryList: View, Equatable {
    var workspace: ChatWorkspaceModel
    let window: ChatWindowModel
    let snapshot: ConversationSidebarSnapshot?
    let notice: DrawerNotice?
    let undo: DrawerUndo?
    let actions: ConversationHistoryActions
    let onUndo: () -> Void
    let onInteractionChanged: (Bool) -> Void
    let history: DrawerHistory

    @FocusState private var isSearchFocused: Bool
    @State private var batch = Set<ConversationAddress>()
    @State private var isScrolling = false
    @State private var isTrackingMenu = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspace === rhs.workspace && lhs.window === rhs.window && lhs.history === rhs.history
            && lhs.snapshot == rhs.snapshot && lhs.notice == rhs.notice && lhs.undo == rhs.undo
    }

    var body: some View {
        ZStack {
            if window.search.isActive {
                ConversationSearchList(search: window.search, open: actions.openSearch, ask: actions.askSearch)
            } else {
                conversationList
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !window.search.isActive { viewOptions }
        }
        .searchable(text: Bindable(window.search).query, placement: .sidebar, prompt: "Search")
        .searchFocused($isSearchFocused)
        .onChange(of: window.search.focusRequest, initial: true) { _, request in
            if request > 0 {
                window.cancelComposerFocus()
                isSearchFocused = true
            }
        }
        .safeAreaBar(edge: .bottom) { statusBar }
    }

    @ViewBuilder
    private var conversationList: some View {
        let items = snapshot?.items ?? []
        let sections = ConversationSidebarSections.sections(of: items)
        let drafts = snapshot?.drafts ?? []
        List(selection: Binding(get: { selection }, set: select)) {
            if !drafts.isEmpty {
                draftsSection(drafts, hiddenCount: snapshot?.hiddenDraftCount ?? 0)
            }
            ForEach(sections) { section in
                switch section.kind {
                case let .pinned(summary):
                    foldableSection(summary, setFolded: { workspace.drawerPreferences.isPinnedFolded = $0 }) {
                        rows(section.rows)
                    } title: {
                        Text("Pinned")
                    }
                case let .automations(summary, hiddenRowCount):
                    foldableSection(summary, setFolded: { workspace.drawerPreferences.isAutomationsFolded = $0 }) {
                        rows(section.rows)
                        if hiddenRowCount > 0 {
                            Button("Show \(hiddenRowCount) more") { window.revealAllAutomations() }
                                .buttonStyle(.link)
                        }
                    } title: {
                        Label("Automations", systemImage: "clock.arrow.circlepath")
                    }
                case let .project(header):
                    foldableSection(header.summary, setFolded: { workspace.setFolded($0, project: header.key, in: window) }) {
                        rows(section.rows)
                    } title: {
                        projectTitle(header)
                    }
                case .chats:
                    Section("Chats") { rows(section.rows) }
                case let .settled(summary, hiddenRowCount):
                    settledSection(summary, rows: section.rows, hiddenRowCount: hiddenRowCount)
                case .unsectioned:
                    Section {
                        rows(section.rows)
                    } header: {
                        if !drafts.isEmpty { Text("Chats") }
                    }
                }
            }
            ConversationHistoryLoadingFooter(workspace: workspace, states: snapshot?.hostStates ?? [], open: actions.open)
                .buttonStyle(.link)
        }
        .listStyle(.sidebar)
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .contextMenu(forSelectionType: ConversationAddress.self) { addresses in
            if let row = singleRow(in: addresses, of: items) {
                menu(for: row)
            } else if addresses.count > 1 {
                batchMenu(for: addresses, of: items)
            }
        } primaryAction: { addresses in
            if let row = singleRow(in: addresses, of: items) {
                window.focusAfterOpening(.conversation(row.address), perform: actions.focusComposer)
            }
        }
        .onDeleteCommand {
            let chosen = selectedRows(selection, in: items)
            if !chosen.isEmpty, chosen.allSatisfy(\.isSettled) {
                actions.unsettle(chosen.map(\.address))
            } else {
                let settleable = chosen.filter(\.canSettle).map(\.address)
                if !settleable.isEmpty { actions.settle(settleable) }
            }
        }
        .overlay { placeholder(isEmpty: snapshot != nil && items.isEmpty && drafts.isEmpty) }
        .onChange(of: window.navigationAddress) {
            if !batch.isEmpty { batch.removeAll() }
        }
        .onScrollPhaseChange { _, phase in
            isScrolling = phase != .idle
            onInteractionChanged(isScrolling || isTrackingMenu)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            isTrackingMenu = true
            onInteractionChanged(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            isTrackingMenu = false
            onInteractionChanged(isScrolling)
        }
        .onDisappear {
            batch.removeAll()
            isTrackingMenu = false
            isScrolling = false
            onInteractionChanged(false)
        }
    }

    private var selection: Set<ConversationAddress> {
        if !batch.isEmpty { return batch }
        guard let address = window.navigationAddress else { return [] }
        return [address]
    }

    private func select(_ addresses: Set<ConversationAddress>) {
        history.pauseForNavigation()
        batch = addresses.count > 1 ? addresses : []
        guard addresses.count == 1, let address = addresses.first, address != window.navigationAddress else { return }
        let event = NSApp.currentEvent
        let click = (event?.type == .leftMouseDown || event?.type == .leftMouseUp)
            && event?.modifierFlags.isDisjoint(with: [.command, .shift, .control]) == true
        guard actions.open(address) != .refusedWhileDictating, click else { return }
        window.focusAfterOpening(.conversation(address), perform: actions.focusComposer)
    }

    private func foldableSection(_ summary: ConversationSectionSummary, setFolded: @escaping (Bool) -> Void,
                                 @ViewBuilder content: () -> some View,
                                 @ViewBuilder title: () -> some View) -> some View {
        Section(isExpanded: Binding(get: { summary.fold == .expanded }, set: { setFolded(!$0) })) {
            content()
        } header: {
            sectionHeader(summary, title: title)
        }
    }

    @ViewBuilder
    private func settledSection(_ summary: ConversationSectionSummary, rows sectionRows: [ConversationSidebarRow],
                                hiddenRowCount: Int) -> some View {
        let header = sectionHeader(summary) {
            HStack(spacing: 6) {
                Text("Settled")
                Text(summary.rowCount, format: .number)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        let isExpanded = Binding(get: { summary.fold == .expanded },
                                 set: { workspace.drawerPreferences.isSettledFolded = !$0 })
        switch summary.fold {
        case .expanded:
            Section(isExpanded: isExpanded) {
                rows(sectionRows)
                if hiddenRowCount > 0 {
                    Button("Show \(hiddenRowCount) more") { window.revealMoreSettled() }
                        .buttonStyle(.link)
                }
            } header: {
                header
            }
        case .folded:
            Section(isExpanded: isExpanded) {
                EmptyView()
            } header: {
                header
            }
            rows(sectionRows)
        }
    }

    private func sectionHeader(_ summary: ConversationSectionSummary, @ViewBuilder title: () -> some View) -> some View {
        HStack(spacing: 6) {
            title()
            Spacer(minLength: 0)
            if summary.fold == .folded {
                if let liveActivity = summary.liveActivity, let symbol = ConversationRowStatus.symbol(for: liveActivity) {
                    Image(systemName: symbol.name)
                        .fontWeight(.semibold)
                        .foregroundStyle(symbol.style)
                        .help(symbol.label)
                        .accessibilityLabel(symbol.label)
                }
                if summary.unreadCount > 0 {
                    Circle()
                        .fill(.tint)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("\(summary.unreadCount) unread")
                }
            }
        }
    }

    private func projectTitle(_ header: ConversationProjectHeader) -> some View {
        HStack(spacing: 6) {
            Text(header.title)
                .lineLimit(1)
                .truncationMode(.head)
            if let hostName = header.hostName {
                Text(hostName)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    private func rows(_ rows: [ConversationSidebarRow]) -> some View {
        ForEach(rows) { row in
            ConversationSourceRow(row: row, onTarget: history.pauseForNavigation) { actions.settle([row.address]) }
                .equatable()
                .contentTransition(.identity)
                .tag(row.address)
                .typeSelectEquivalent(row.title)
                .accessibilityIdentifier("conversation-row-\(row.id)")
        }
    }

    private func draftsSection(_ drafts: [UnsentDraftRow], hiddenCount: Int) -> some View {
        Section("Drafts") {
            ForEach(drafts) { draft in
                UnsentDraftSourceRow(row: draft) { openDraft(draft.address) }
                    .equatable()
                    .contentTransition(.identity)
                    .accessibilityIdentifier("unsent-draft-\(draft.address.draftID)")
                    .contextMenu {
                        Button("Open Draft", systemImage: "square.and.pencil") { openDraft(draft.address) }
                        Divider()
                        Button("Discard Draft", systemImage: "trash", role: .destructive) { actions.discardDraft(draft.address) }
                    }
            }
            if hiddenCount > 0 {
                Button("Show \(hiddenCount) more") { window.revealAllDrafts() }
                    .buttonStyle(.link)
            }
        }
    }

    private func openDraft(_ address: UnsentDraftAddress) {
        batch.removeAll()
        actions.openDraft(address)
        window.focusAfterOpening(.draft(address), perform: actions.focusComposer)
    }

    private func singleRow(in addresses: Set<ConversationAddress>, of items: [ConversationSidebarItem]) -> ConversationSidebarRow? {
        guard addresses.count == 1, let address = addresses.first else { return nil }
        for case let .row(row) in items where row.address == address { return row }
        return nil
    }

    private func selectedRows(_ addresses: Set<ConversationAddress>, in items: [ConversationSidebarItem]) -> [ConversationSidebarRow] {
        items.compactMap { item in
            guard case let .row(row) = item, addresses.contains(row.address) else { return nil }
            return row
        }
    }

    @ViewBuilder
    private func menu(for row: ConversationSidebarRow) -> some View {
        ForEach(actions.rowMenuItems(for: row)) { item in
            Button(item.title, systemImage: item.systemImage, action: item.perform)
        }
    }

    @ViewBuilder
    private func batchMenu(for addresses: Set<ConversationAddress>, of items: [ConversationSidebarItem]) -> some View {
        let chosen = selectedRows(addresses, in: items)
        Button("Mark \(chosen.count) as Read", systemImage: "envelope.open") {
            actions.markRead(chosen.map(\.address))
        }
        if !chosen.isEmpty, chosen.allSatisfy(\.isSettled) {
            Button("Unsettle \(chosen.count) Chats", systemImage: ConversationSettlementSymbol.unsettle) {
                actions.unsettle(chosen.map(\.address))
            }
        } else {
            let settleable = chosen.filter(\.canSettle)
            Button("Settle \(settleable.count) Chats", systemImage: ConversationSettlementSymbol.settle) {
                actions.settle(settleable.map(\.address))
            }
            .disabled(settleable.isEmpty)
        }
    }

    @ViewBuilder
    private func placeholder(isEmpty: Bool) -> some View {
        if isEmpty, snapshot?.hostStates.contains(where: \.isLoading) == true {
            ProgressView()
                .accessibilityLabel("Loading history")
        } else if isEmpty, snapshot?.hostStates.contains(where: { $0.canLoadMore || $0.hasDiscardedHeaders || !$0.unloadedPins.isEmpty }) == true {
            EmptyView()
        } else if isEmpty, workspace.drawerPreferences.unreadOnly {
            ContentUnavailableView {
                Label("All Caught Up", systemImage: "checkmark.circle")
            } actions: {
                Button("Show All Chats") { workspace.drawerPreferences.unreadOnly = false }
            }
        } else if isEmpty {
            ContentUnavailableView("No Conversations", systemImage: "clock.arrow.circlepath")
        }
    }

    private var statusBar: some View {
        let reporting = snapshot?.hostStates.filter { $0.status != nil } ?? []
        return VStack(alignment: .leading, spacing: 6) {
            if let undo {
                HStack {
                    Text(undo.message)
                    Spacer(minLength: 0)
                    Button("Undo", action: onUndo)
                        .buttonStyle(.borderless)
                }
                .transition(.opacity)
            }
            if let notice {
                Text(notice.message)
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .transition(.opacity)
            }
            ForEach(reporting) { state in
                if let status = state.status { HostStatusText(status: status) }
            }
            HStack(spacing: 2) {
                ClaudeUsageRingButton(workspace: workspace, diameter: 20)
                    .help("Show Claude usage")
                UsageRingButton(workspace: workspace, diameter: 20)
                    .help("Show Codex usage")
                GeminiUsageRingButton(workspace: workspace, diameter: 20)
                    .help("Show Gemini usage")
                Spacer(minLength: 0)
            }
        }
        .scaledFont(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .animation(reduceMotion ? nil : .default, value: notice)
        .animation(reduceMotion ? nil : .default, value: undo)
    }
}

private extension ConversationHistoryList {
    var viewOptions: some View {
        let preferences = workspace.drawerPreferences
        return HStack(spacing: 6) {
            Picker("View", selection: Bindable(preferences).mode) {
                Text("Priority").tag(ConversationDrawerMode.priority)
                Text("Projects").tag(ConversationDrawerMode.projects)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            Toggle(isOn: Bindable(preferences).unreadOnly) {
                Label("Unread Only", systemImage: preferences.unreadOnly ? "envelope.badge.fill" : "envelope.badge")
            }
            .labelStyle(.iconOnly)
            .toggleStyle(.button)
            .help(preferences.unreadOnly ? "Show all chats" : "Show only unread chats")
            optionsMenu
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    var optionsMenu: some View {
        AppMenu(trigger: .icon) {
            Button(ChatCommand.markAllRead.title(in: nil)) { history.markAllRead(in: workspace) }
            Button(ChatCommand.collapseAllSections.title(in: nil)) { workspace.setAllSectionsFolded(true, in: window) }
            Button(ChatCommand.expandAllSections.title(in: nil)) { workspace.setAllSectionsFolded(false, in: window) }
        } label: {
            Label("View Options", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("View options")
    }
}

struct ConversationSourceRow: View, Equatable {
    let row: ConversationSidebarRow
    let onTarget: @MainActor () -> Void
    let settle: () -> Void
    @State private var isHovered = false
    @Environment(\.sidebarRowSize) private var rowSize
    @Environment(\.interfaceScale) private var scale
    @Environment(\.backgroundProminence) private var prominence

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.row == rhs.row }

    var body: some View {
        let provider = row.provider
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: dotSpacing) {
                Circle()
                    .fill(prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                    .frame(width: dotDiameter, height: dotDiameter)
                    .opacity(row.isUnread ? 1 : 0)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.title)
                        .scaledFont(rowSize.titleFont)
                        .fontWeight(row.isUnread ? .semibold : .regular)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(row.dateLabel)
                        .scaledFont(rowSize.detailFont)
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 20 * scale, alignment: .trailing)
                        .opacity(row.isLoading || (isHovered && row.canSettle) ? 0 : 1)
                        .overlay(alignment: .trailing) {
                            if row.isLoading {
                                ProgressView().controlSize(.mini).accessibilityLabel("Loading conversation")
                            } else if isHovered, row.canSettle {
                                Button("Settle", systemImage: ConversationSettlementSymbol.settle, action: settle)
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                    .scaledFont(rowSize.detailFont)
                                    .help("Settle")
                            }
                        }
                }
            }
            HStack(spacing: 4) {
                Image(provider.markImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: rowSize.markSize * scale, height: rowSize.markSize * scale)
                    .accessibilityLabel("\(provider.displayName) conversation")
                if row.isAutomation {
                    Image(systemName: "clock.arrow.circlepath")
                        .accessibilityLabel("Automation")
                }
                if row.isMuted {
                    Image(systemName: "bell.slash")
                        .accessibilityLabel("Muted")
                }
                if let route = row.inferenceProvider {
                    ConversationProviderMark(route: route)
                }
                if row.forkSource != nil {
                    Image(systemName: "arrow.triangle.branch")
                        .accessibilityLabel("Forked conversation")
                }
                Text(folderName)
                    .truncationMode(.middle)
                if row.showsHostLabel {
                    Text("·")
                    Text(row.hostName)
                        .layoutPriority(1)
                }
                if let availability = row.availabilityLabel {
                    Text("·")
                    Text(availability)
                        .layoutPriority(1)
                }
                Spacer(minLength: 4)
                ConversationRowStatus(activity: row.activity, questionCount: row.questionCount, address: row.address,
                                      isProbablyDone: row.isProbablyDone)
                    .layoutPriority(2)
            }
            .scaledFont(rowSize.detailFont)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.leading, dotDiameter + dotSpacing)
        }
        .contentShape(.rect)
        .help("\(row.title)\n\(row.hostName) · \(row.workingDirectory)")
        .onHover { hovered in
            isHovered = hovered
            if hovered { onTarget() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(row.isUnread ? "Unread" : "")
    }

    private var folderName: String {
        (row.workingDirectory as NSString).lastPathComponent
    }

    private var dotDiameter: CGFloat { 6 * scale }
    private var dotSpacing: CGFloat { 6 * scale }
}

private struct UnsentDraftSourceRow: View, Equatable {
    let row: UnsentDraftRow
    let open: () -> Void
    @Environment(\.sidebarRowSize) private var rowSize
    @Environment(\.interfaceScale) private var scale

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.row == rhs.row }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.title)
                        .scaledFont(rowSize.titleFont)
                        .fontWeight(row.isSelected ? .semibold : nil)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let ageLabel = row.ageLabel {
                        Text(ageLabel)
                            .scaledFont(rowSize.detailFont)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 4) {
                    if let provider = row.provider {
                        Image(provider.markImage)
                            .resizable()
                            .scaledToFit()
                            .frame(width: rowSize.markSize * scale, height: rowSize.markSize * scale)
                            .accessibilityLabel("\(provider.displayName) draft")
                    }
                    Text((row.workingDirectory as NSString).lastPathComponent)
                        .truncationMode(.middle)
                    if row.showsHostLabel {
                        Text("·")
                        Text(row.hostName)
                            .layoutPriority(1)
                    }
                }
                .scaledFont(rowSize.detailFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .padding(.leading, 12 * scale)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(row.workingDirectory.isEmpty ? row.hostName : "\(row.hostName) · \(row.workingDirectory)")
        .accessibilityAddTraits(row.isSelected ? .isSelected : [])
    }
}

private struct ConversationRowStatus: View {
    let activity: CodexGatewayDaemon.ActivityState?
    let questionCount: Int?
    let address: ConversationAddress
    let isProbablyDone: Bool

    var body: some View {
        HStack(spacing: 4) {
            if isProbablyDone {
                Image(systemName: ConversationSettlementSymbol.settle)
                    .foregroundStyle(.green)
                    .help("Probably done")
                    .accessibilityLabel("Probably done")
            }
            if let questionCount, questionCount > 0 {
                Label("\(questionCount)", systemImage: "questionmark.bubble")
                    .labelStyle(.titleAndIcon)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                    .accessibilityLabel(questionCount == 1 ? "Has a question" : "\(questionCount) questions")
                    .accessibilityIdentifier("conversation-questions-\(address.id)")
            }
            if let activity, let symbol = Self.symbol(for: activity) {
                Image(systemName: symbol.name)
                    .fontWeight(.semibold)
                    .foregroundStyle(symbol.style)
                    .help(symbol.label)
                    .accessibilityLabel(symbol.label)
            }
        }
    }

    static func symbol(for activity: CodexGatewayDaemon.ActivityState) -> (name: String, label: String, style: HierarchicalShapeStyle)? {
        switch activity {
        case .working: ("ellipsis.circle.fill", "Working", .primary)
        case .waiting: ("hand.raised.fill", "Needs input", .primary)
        case .unknown: ("questionmark.circle", "Checking status", .tertiary)
        case .idle: nil
        }
    }
}

extension SidebarRowSize {
    var titleFont: Font {
        switch self {
        case .small: .subheadline
        case .medium: .body
        case .large: .title3
        @unknown default: .body
        }
    }

    var detailFont: Font {
        switch self {
        case .small: .footnote
        case .medium: .subheadline
        case .large: .callout
        @unknown default: .subheadline
        }
    }

    var markSize: CGFloat {
        switch self {
        case .small: 10
        case .large: 13
        default: 11
        }
    }
}
#endif
