import SwiftUI

struct ConversationHistoryList: View, Equatable {
    var workspace: ChatWorkspaceModel
    let window: ChatWindowModel
    let snapshot: ConversationSidebarSnapshot?
    let notice: DrawerNotice?
    let undo: DrawerUndo?
    let actions: ConversationHistoryActions
    let onUndo: () -> Void
    let risingRowIDs: Set<String>
    let onInteractionChanged: (Bool) -> Void

    @Environment(DrawerActionMenu.self) private var actionMenu
    private var rowMenu: ScrollItemContextMenu<ConversationAddress> { actionMenu.rows }
    @State private var isScrolling = false
    @State private var swipedEdges: Set<String> = []
    @State private var selection: Set<ConversationAddress>?
    @Environment(AppThemeStore.self) private var themeStore
    @Environment(DrawerMotion.self) private var drawerMotion: DrawerMotion?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var headerIconWidth: CGFloat = 18

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspace === rhs.workspace && lhs.window === rhs.window && lhs.snapshot == rhs.snapshot
            && lhs.notice == rhs.notice && lhs.undo == rhs.undo && lhs.risingRowIDs == rhs.risingRowIDs
    }

    var body: some View {
        ZStack {
            DrawerBackground()
            ZStack {
                if selection == nil, window.search.isActive {
                    ConversationSearchList(search: window.search, open: actions.openSearch, ask: actions.askSearch)
                } else {
                    content
                }
            }
            .safeAreaBar(edge: .top, spacing: 0) {
                header.scrollItemMenuObstruction(rowMenu)
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                bottomBar
                    .background { DrawerBottomBarBackground() }
            }
            .scrollEdgeEffectHidden(true, for: .bottom)
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        if let selection {
            selectionBar(selection, items: snapshot?.items ?? [])
                .scrollItemMenuObstruction(rowMenu)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        } else {
            VStack(spacing: 0) {
                statusMessages
                    .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0), value: notice)
                    .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0), value: undo)
                DrawerSearchField(search: window.search)
                    .scrollItemMenuObstruction(rowMenu)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        let items = snapshot?.items ?? []
        let drafts = selection == nil ? snapshot?.drafts ?? [] : []
        let firstItemID = drafts.isEmpty ? items.first?.id : nil

        ScrollView {
            LazyVStack(spacing: DrawerListMetrics.rowSpacing) {
                if !drafts.isEmpty {
                    draftsSection(drafts, above: items.first)
                }
                if items.isEmpty, isAnyHostLoading {
                    ProgressView("Loading history…")
                        .padding(20)
                        .appContentSurface(.standard, in: .rect(cornerRadius: 18))
                } else if items.isEmpty, snapshot?.hostStates.contains(where: { $0.canLoadMore || $0.hasDiscardedHeaders || !$0.unloadedPins.isEmpty }) == true {
                    emptyCard(systemImage: "clock.arrow.circlepath", title: "More history not loaded")
                } else if items.isEmpty, snapshot != nil {
                    emptyState
                } else {
                    ForEach(items.enumerated(), id: \.element.id) { index, item in
                        switch item {
                        case let .pinnedHeader(summary):
                            sectionHeader(summary, identifier: "drawer-pinned",
                                          isFirst: item.id == firstItemID) {
                                workspace.drawerPreferences.isPinnedFolded = summary.fold == .expanded
                            } title: {
                                sectionTitle("Pinned", systemImage: "pin.fill")
                            }
                        case let .automationsHeader(summary):
                            sectionHeader(summary, identifier: "drawer-automations",
                                          isFirst: item.id == firstItemID) {
                                workspace.drawerPreferences.isAutomationsFolded = summary.fold == .expanded
                            } title: {
                                sectionTitle("Automations", systemImage: "clock.arrow.circlepath")
                            }
                        case let .moreAutomations(hiddenCount):
                            DrawerMoreButton(title: "Show \(hiddenCount) more") {
                                withAnimation(reduceMotion ? nil : .snappy) { window.revealAllAutomations() }
                            }
                        case .chatsHeader:
                            DrawerSectionHeader(title: "Chats", systemImage: "bubble.left.and.bubble.right.fill", isFirst: false)
                        case let .project(header):
                            sectionHeader(header.summary, identifier: "drawer-project-\(header.key)",
                                          isFirst: item.id == firstItemID) {
                                workspace.setFolded(header.summary.fold == .expanded, project: header.key, in: window)
                            } title: {
                                projectTitle(header)
                            }
                        case let .more(key, hiddenCount):
                            DrawerMoreButton(title: "Show \(hiddenCount) more") {
                                withAnimation(reduceMotion ? nil : .snappy) { window.reveal(project: key) }
                            }
                        case let .settledHeader(summary):
                            sectionHeader(summary, identifier: "drawer-settled",
                                          isFirst: item.id == firstItemID) {
                                workspace.drawerPreferences.isSettledFolded = summary.fold == .expanded
                            } title: {
                                sectionTitle("Settled", systemImage: ConversationSettlementSymbol.shelf)
                            }
                        case let .moreSettled(hiddenCount):
                            DrawerMoreButton(title: "Show \(hiddenCount) more") {
                                withAnimation(reduceMotion ? nil : .snappy) { window.revealMoreSettled() }
                            }
                        case let .row(row):
                            let separatesNextRow = if index + 1 < items.count, case .row = items[index + 1] {
                                true
                            } else {
                                false
                            }
                            rowView(row)
                                .drawerRowDivider(when: separatesNextRow)
                                .zIndex(risingRowIDs.contains(row.id) ? 1 : 0)
                                .transition(.opacity)
                        }
                    }
                }
                ConversationHistoryLoadingFooter(workspace: workspace, states: snapshot?.hostStates ?? [], open: actions.open)
                    .fontWeight(.medium)
                    .foregroundStyle(themeStore.theme.colors.accentTint)
                    .buttonStyle(ResponsiveButtonStyle(feedback: .disclosure, pressedScale: 0.99, pressedOpacity: 0.8))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentMargins(.horizontal, 12, for: .scrollContent)
        .contentMargins(.top, 6, for: .scrollContent)
        .contentMargins(.bottom, 20, for: .scrollContent)
        .scrollIndicators(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .swipeActionsContainer()
        .gesture(DrawerRowPress(menu: actionMenu, motion: selection == nil && swipedEdges.isEmpty ? drawerMotion : nil,
                                reduceMotion: reduceMotion))
        .onScrollPhaseChange { _, phase in
            isScrolling = phase != .idle
            reportInteraction()
        }
        .onChange(of: rowMenu.liftedID) { reportInteraction() }
        .onChange(of: actionMenu.session?.id) { reportInteraction() }
        .onDisappear {
            actionMenu.dismiss()
            isScrolling = false
            swipedEdges = []
            onInteractionChanged(false)
        }
        .refreshable { await workspace.refreshAllHosts() }
    }

    @ViewBuilder
    private func rowView(_ row: ConversationSidebarRow) -> some View {
        let isSelecting = selection != nil
        ConversationRow(row: row, actions: actions, contextMenu: rowMenu,
                        selection: selection.map { $0.contains(row.address) },
                        toggleSelection: { toggleSelection(row.address) })
            .equatable()
            // Host-qualified, so automation and VoiceOver can name
            // the exact row on the exact gateway.
            .accessibilityIdentifier("conversation-row-\(row.id)")
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if !isSelecting {
                    let toggle = actions.readToggle(for: row)
                    Button(action: toggle.perform) {
                        Label(row.isUnread ? "Read" : "Unread", systemImage: toggle.systemImage)
                    }
                    .tint(themeStore.theme.colors.accentTint)
                }
            } onPresentationChanged: { shown in
                swipeChanged(row.id + "|leading", shown: shown)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                if isSelecting {
                    EmptyView()
                } else if row.isSettled {
                    Button { actions.unsettle([row.address]) } label: {
                        Label("Unsettle", systemImage: ConversationSettlementSymbol.unsettle)
                    }
                    .tint(.indigo)
                } else if row.canSettle {
                    Button { actions.settle([row.address]) } label: {
                        Label("Settle", systemImage: ConversationSettlementSymbol.settle)
                    }
                    .tint(.green)
                }
            } onPresentationChanged: { shown in
                swipeChanged(row.id + "|trailing", shown: shown)
            }
    }

    @ViewBuilder
    private func draftsSection(_ drafts: [UnsentDraftRow], above firstItem: ConversationSidebarItem?) -> some View {
        DrawerSectionHeader(title: "Drafts", systemImage: "square.and.pencil", isFirst: true)
        ForEach(drafts.enumerated(), id: \.element.id) { index, draft in
            UnsentDraftRowView(row: draft, open: { actions.openDraft(draft.address) },
                               discard: { actions.discardDraft(draft.address) })
                .equatable()
                .accessibilityIdentifier("unsent-draft-\(draft.address.draftID)")
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) { actions.discardDraft(draft.address) } label: {
                        Label("Discard", systemImage: "trash")
                    }
                } onPresentationChanged: { shown in
                    swipeChanged("draft-\(draft.address.draftID)|trailing", shown: shown)
                }
                .drawerRowDivider(when: index + 1 < drafts.count)
                .transition(.opacity)
        }
        if let hidden = snapshot?.hiddenDraftCount, hidden > 0 {
            DrawerMoreButton(title: "Show \(hidden) more") {
                withAnimation(reduceMotion ? nil : .snappy) { window.revealAllDrafts() }
            }
        }
        if case .row? = firstItem {
            DrawerSectionHeader(title: "Chats", systemImage: "bubble.left.and.bubble.right.fill", isFirst: false)
        }
    }

    private func swipeChanged(_ edge: String, shown: Bool) {
        if shown { swipedEdges.insert(edge) } else { swipedEdges.remove(edge) }
        reportInteraction()
    }

    private func reportInteraction() {
        onInteractionChanged(isScrolling || !swipedEdges.isEmpty || rowMenu.liftedID != nil || actionMenu.session != nil)
    }

    private func sectionHeader(_ summary: ConversationSectionSummary, identifier: String,
                                isFirst: Bool, toggle: @escaping () -> Void,
                                @ViewBuilder title: () -> some View) -> some View {
        let isFolded = summary.fold == .folded
        return Button(action: toggle) {
            HStack(spacing: 8) {
                title()
                Spacer(minLength: 8)
                if isFolded {
                    if let liveActivity = summary.liveActivity {
                        ConversationActivityIndicator(state: liveActivity, style: .labeled)
                    }
                    if summary.unreadCount > 0 {
                        Circle()
                            .fill(themeStore.theme.colors.accentTint)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                    }
                }
                Text(summary.rowCount, format: .number)
                    .font(.footnote.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .accessibilityHidden(true)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isFolded ? -90 : 0))
                    .accessibilityHidden(true)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: ControlMetrics.minimumTarget, alignment: .leading)
            .glassTapTarget(cornerRadius: DrawerListMetrics.cardCornerRadius)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .disclosure, pressedScale: 0.985, pressedOpacity: 0.9))
        .padding(.top, isFirst ? (isFolded ? 0 : -6) : (isFolded ? 4 : 2))
        .padding(.bottom, isFolded ? 0 : -DrawerListMetrics.rowSpacing)
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(foldValue(summary, isFolded: isFolded))
        .accessibilityIdentifier(identifier)
    }

    private func sectionTitle(_ title: LocalizedStringKey, systemImage: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
                .frame(width: headerIconWidth, alignment: .center)
                .accessibilityHidden(true)
            Text(title)
        }
    }

    private func projectTitle(_ header: ConversationProjectHeader) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.fill")
                .font(.subheadline.weight(.semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
                .frame(width: headerIconWidth, alignment: .center)
                .accessibilityHidden(true)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(header.title)
                    .lineLimit(1)
                    .truncationMode(.head)
                if let hostName = header.hostName {
                    Text(hostName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(themeStore.theme.drawerHostForeground)
                        .lineLimit(1)
                }
            }
        }
    }

    private func foldValue(_ summary: ConversationSectionSummary, isFolded: Bool) -> String {
        let state = isFolded ? "Collapsed" : "Expanded"
        let chats = "\(state), \(summary.rowCount) \(summary.rowCount == 1 ? "chat" : "chats")"
        return isFolded && summary.unreadCount > 0 ? "\(chats), \(summary.unreadCount) unread" : chats
    }

    private func toggleSelection(_ address: ConversationAddress) {
        guard var chosen = selection else { return }
        if chosen.remove(address) == nil { chosen.insert(address) }
        selection = chosen
    }

    private func selectionBar(_ chosen: Set<ConversationAddress>, items: [ConversationSidebarItem]) -> some View {
        let rows = items.compactMap { item -> ConversationSidebarRow? in
            guard case let .row(row) = item, chosen.contains(row.address) else { return nil }
            return row
        }
        let addresses = rows.map(\.address)
        let unsettles = !rows.isEmpty && rows.allSatisfy(\.isSettled)
        let settleable = rows.filter(\.canSettle).map(\.address)
        return HStack(spacing: 12) {
            Button {
                actions.markRead(addresses)
                selection = nil
            } label: {
                Label("Mark Read", systemImage: "envelope.open")
            }
            .disabled(addresses.isEmpty)
            Spacer(minLength: 0)
            Text(addresses.isEmpty ? "Select chats" : "\(addresses.count) selected")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
            Spacer(minLength: 0)
            if unsettles {
                Button {
                    actions.unsettle(addresses)
                    selection = nil
                } label: {
                    Label("Unsettle \(addresses.count)", systemImage: ConversationSettlementSymbol.unsettle)
                }
            } else {
                Button {
                    actions.settle(settleable)
                    selection = nil
                } label: {
                    Label(settleable.isEmpty ? "Settle" : "Settle \(settleable.count)", systemImage: ConversationSettlementSymbol.settle)
                }
                .disabled(settleable.isEmpty)
            }
        }
        .labelStyle(.titleAndIcon)
        .font(.subheadline.weight(.semibold))
        .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 0.97, pressedOpacity: 0.9))
        .padding(.horizontal, 18)
        .frame(height: 50)
        .appGlass(in: .capsule, interactive: true)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private var isAnyHostLoading: Bool {
        snapshot?.hostStates.contains { $0.isLoading } == true
    }

    /// A failing gateway keeps its cached rows, so the error has to say which
    /// host is unreachable instead of letting the list look merely short.
    @ViewBuilder
    private var statusMessages: some View {
        let reporting = snapshot?.hostStates.filter { $0.status != nil } ?? []
        if notice != nil || undo != nil || reporting.isEmpty == false {
            VStack(alignment: .leading, spacing: 0) {
                if let undo {
                    HStack(spacing: 12) {
                        Text(undo.message)
                        Spacer(minLength: 0)
                        Button(action: onUndo) {
                            Text("Undo")
                                .frame(minWidth: ControlMetrics.minimumTarget, minHeight: ControlMetrics.minimumTarget)
                                .contentShape(.rect)
                        }
                        .foregroundStyle(themeStore.theme.colors.accentTint)
                        .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 0.96, pressedOpacity: 0.9))
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 50)
                }
                if notice != nil || reporting.isEmpty == false {
                    VStack(alignment: .leading, spacing: 4) {
                        if let notice {
                            Text(notice.message)
                                .foregroundStyle(.red)
                                .lineLimit(3)
                        }
                        ForEach(reporting) { state in
                            if let status = state.status { HostStatusText(status: status) }
                        }
                    }
                    .font(.footnote)
                    .padding(.vertical, 14)
                }
            }
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .appGlass(in: .rect(cornerRadius: 25))
            .scrollItemMenuObstruction(rowMenu)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if workspace.drawerPreferences.unreadOnly {
            VStack(spacing: 12) {
                emptyCard(systemImage: "checkmark.circle", title: "All caught up")
                Button("Show All Chats") { workspace.drawerPreferences.unreadOnly = false }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(themeStore.theme.colors.accentTint)
                    .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 0.97, pressedOpacity: 0.9))
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("No conversations yet")
                    .font(.headline)
            }
            .padding(20)
            .appContentSurface(.standard, in: .rect(cornerRadius: 18))
        }
    }

    private func emptyCard(systemImage: String, title: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(.secondary)
                .symbolEffect(.bounce, options: .nonRepeating)
            Text(title)
                .font(.headline)
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .appContentSurface(.standard, in: .rect(cornerRadius: 18))
    }
}

extension ConversationHistoryList {
    /// Tap starts a chat on the selected host; the menu names every configured
    /// destination so a new prompt's machine is an explicit choice.
    @ViewBuilder
    fileprivate var newConversationControl: some View {
        if workspace.hasMultipleHosts, let selectedHostID = workspace.selectedHostID {
            AppMenu(trigger: .icon) {
                ForEach(workspace.settings.hosts) { host in
                    Button {
                        actions.startNew(host.id)
                    } label: {
                        if host.id == selectedHostID {
                            Label(host.displayName, systemImage: "checkmark")
                        } else {
                            Text(host.displayName)
                        }
                    }
                }
            } label: {
                GlassToolbarControl(height: 44, horizontalPadding: 0) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 19, weight: .semibold))
                }
            } primaryAction: {
                actions.startNew(selectedHostID)
            }
            .accessibilityLabel("New Conversation")
            .accessibilityHint("Long press to choose a host")
            .accessibilityIdentifier("new-conversation")
        } else if let selectedHostID = workspace.selectedHostID {
            GlassCircleButton(systemImage: "square.and.pencil", symbolSize: 19) { actions.startNew(selectedHostID) }
                .accessibilityLabel("New Conversation")
                .accessibilityIdentifier("new-conversation")
        }
    }

    @ViewBuilder
    fileprivate var header: some View {
        // Keep adjacent controls separate: a blending distance above
        // the HStack gap distorts the circular surfaces even at rest.
        GlassEffectContainer(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 12) {
                    GlassCircleButton(systemImage: "gearshape", action: actions.showSettings)
                        .accessibilityLabel("Settings")
                    ConversationDrawerFilterButton(workspace: workspace, window: window) {
                        withAnimation(reduceMotion ? nil : .snappy) { selection = [] }
                    }
                }
                UsageRingsControl(workspace: workspace)
                    .frame(maxWidth: .infinity)
                if selection != nil {
                    Button("Done") {
                        withAnimation(reduceMotion ? nil : .snappy) { selection = nil }
                    }
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 0.96, pressedOpacity: 0.9))
                    .appGlass(in: .capsule, interactive: true)
                } else {
                    newConversationControl
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }
}
