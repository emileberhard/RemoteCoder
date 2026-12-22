import OSLog
import SwiftUI

struct ChatTranscriptView<QuestionContent: View, BottomBar: View>: View {
    #if os(macOS)
    private let isEmpty: Bool
    #else
    private let conversation: ConversationAddress?
    private let visit: TranscriptReadingPosition
    private let items: [ChatStreamItem]
    private let renderedMessages: RenderedMessageStore
    #endif
    @State private var sheets = TranscriptSheets()
    private let content: (TranscriptSheets) -> TranscriptContentView<QuestionContent, BottomBar>

    init(conversation: ConversationAddress?, items: [ChatStreamItem], readingPosition: TranscriptReadingPosition, rowPresentations: TranscriptRowPresentations, readingScope: UUID, retainedSurfaces: TranscriptSurfaceRetention.Scope?, renderedMessages: RenderedMessageStore,
         forkBoundaries: [UUID: ForkBoundary], editBases: [UUID: MessageEditBase], scrollToRow: TranscriptRowRequest?,
         onFork: @escaping (ChatMessage) -> Void, onEditAsFork: @escaping (ChatMessage) -> Void,
         countChanges: ChangesStartAction?, deliveryActions: MessageDeliveryActions, onToggleTimeline: @escaping (String) -> Void,
         questionCard: @escaping (QuestionPrompt) -> QuestionContent, onRefreshCompaction: (() -> Void)? = nil,
         onBackgroundTap: @escaping () -> Void, historyEdgeStatus: [HistoryEdge.Kind: HistoryEdge.Status],
         canPrefetchOlderHistory: Bool, canLoadHistory: Bool,
         onLoadHistory: @escaping @MainActor (HistoryEdge.Kind) -> Task<Void, Never>?,
         onShowLatest: @escaping @MainActor () -> Void, onFirstContent: @escaping () -> Void, bottomBar: BottomBar?) {
        #if os(macOS)
        isEmpty = items.isEmpty
        #else
        self.conversation = conversation
        visit = readingPosition
        self.items = items
        self.renderedMessages = renderedMessages
        #endif
        content = { sheets in
            TranscriptContentView(items: items, readingPosition: readingPosition, rowPresentations: rowPresentations,
                readingScope: readingScope, retainedSurfaces: retainedSurfaces, renderedMessages: renderedMessages,
                forkBoundaries: forkBoundaries, editBases: editBases, scrollToRow: scrollToRow, onFork: onFork,
                onEditAsFork: onEditAsFork, countChanges: countChanges, deliveryActions: deliveryActions, onToggleTimeline: onToggleTimeline, questionCard: questionCard,
                onRefreshCompaction: onRefreshCompaction, onBackgroundTap: onBackgroundTap,
                historyEdgeStatus: historyEdgeStatus, canPrefetchOlderHistory: canPrefetchOlderHistory,
                canLoadHistory: canLoadHistory, onLoadHistory: onLoadHistory, onShowLatest: onShowLatest, onFirstContent: onFirstContent,
                bottomBar: bottomBar, sheets: sheets)
        }
    }

    var body: some View {
        ZStack {
            #if os(iOS)
            TranscriptColumnWidthReporter()
            TranscriptPager(conversation: conversation, visit: visit, items: items, renderedMessages: renderedMessages,
                            content: TranscriptPageContent { [sheets, content] in content(sheets) })
            #else
            if isEmpty {
                Color.clear.contentShape(Rectangle())
            } else {
                content(sheets)
            }
            #endif
        }
        .sheet(item: $sheets.attachment) { attachment in
            MessageAttachmentViewer(attachment: attachment)
                .chatPresentationDiagnostics("sheet-attachment")
        }
        #if os(iOS)
        .sheet(item: $sheets.selection) { selection in
            NavigationStack {
                ScrollView {
                    Text(selection.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle("Select Text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", role: .close) { sheets.selection = nil }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .chatPresentationDiagnostics("sheet-select-text")
        }
        .onChange(of: ObjectIdentifier(visit)) { sheets.dismiss() }
        #endif
        #if os(macOS)
        .animation(.smooth(duration: 0.2), value: isEmpty)
        #endif
    }
}

@MainActor
@Observable
final class TranscriptSheets {
    var attachment: MessageAttachment?
    #if os(iOS)
    var selection: TranscriptTextSelection?

    func dismiss() {
        attachment = nil
        selection = nil
    }
    #endif
}

struct TranscriptColumn: ViewModifier {
    static let horizontalMargin: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .scaledFrame(maxWidth: ReadableContentWidth.transcript, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Self.horizontalMargin)
    }
}

#if os(iOS)
private struct TranscriptColumnWidthReporter: View {
    @Environment(\.htmlVisualSource) private var htmlVisualSource
    @State private var width: Int?

    var body: some View {
        Color.clear
            .frame(height: 0)
            .onGeometryChange(for: Int.self, of: { Int($0.size.width.rounded()) }) { _, width in
                self.width = width
                report()
            }
            .onChange(of: htmlVisualSource.map { ObjectIdentifier($0.preparation) }) { report() }
            .modifier(TranscriptColumn())
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func report() {
        guard let width else { return }
        htmlVisualSource?.preparation.updateLayoutContext { $0.width = width }
    }
}
#endif

private struct TranscriptContentView<QuestionContent: View, BottomBar: View>: View {
    let items: [ChatStreamItem]
    let readingPosition: TranscriptReadingPosition
    let rowPresentations: TranscriptRowPresentations
    let readingScope: UUID
    let retainedSurfaces: TranscriptSurfaceRetention.Scope?
    /// Pre-parsed presentation per message id; bubbles never parse.
    let renderedMessages: RenderedMessageStore
    let forkBoundaries: [UUID: ForkBoundary]
    let editBases: [UUID: MessageEditBase]
    /// A one-shot send/question request; each request owns its anchor and token.
    let scrollToRow: TranscriptRowRequest?
    let onFork: (ChatMessage) -> Void
    let onEditAsFork: (ChatMessage) -> Void
    let countChanges: ChangesStartAction?
    let deliveryActions: MessageDeliveryActions
    let onToggleTimeline: (String) -> Void
    let questionCard: (QuestionPrompt) -> QuestionContent
    var onRefreshCompaction: (() -> Void)? = nil
    let onBackgroundTap: () -> Void
    let historyEdgeStatus: [HistoryEdge.Kind: HistoryEdge.Status]
    let canPrefetchOlderHistory: Bool
    let canLoadHistory: Bool
    let onLoadHistory: @MainActor (HistoryEdge.Kind) -> Task<Void, Never>?
    let onShowLatest: @MainActor () -> Void
    let onFirstContent: () -> Void
    let bottomBar: BottomBar?
    @InterfaceScaledMetric(relativeTo: .footnote) private var bottomBarHeight = StatusPillMetrics.rowHeight

    #if os(macOS)
    @State private var nativePresentation: TranscriptNativePresentation
    private var follow: TranscriptFollow { nativePresentation.follow }
    private var visibility: TranscriptVisibility { nativePresentation.visibility }
    private var native: TranscriptNativeEndpoint { nativePresentation.endpoint }
    private var scrollHalt: TranscriptScrollHalt { nativePresentation.halt }
    private var rowProjection: TranscriptRowProjection { nativePresentation.rowProjection }
    @State private var visibleHeight: CGFloat = 0
    @State private var isNearTop = false
    @State private var isRunwayShort = false
    @State private var historyRead: TranscriptHistoryRead?
    #else
    @Environment(\.transcriptScroll) private var container
    #endif
    @Environment(\.htmlVisualSource) private var htmlVisualSource
    @State private var appliedRowRequest: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.surfaceVisibility) private var surfaceVisibility
    @Environment(\.appEnergyPolicy) private var energyPolicy
    #endif
    let sheets: TranscriptSheets

    init(items: [ChatStreamItem], readingPosition: TranscriptReadingPosition, rowPresentations: TranscriptRowPresentations, readingScope: UUID, retainedSurfaces: TranscriptSurfaceRetention.Scope?, renderedMessages: RenderedMessageStore,
         forkBoundaries: [UUID: ForkBoundary], editBases: [UUID: MessageEditBase], scrollToRow: TranscriptRowRequest?,
         onFork: @escaping (ChatMessage) -> Void, onEditAsFork: @escaping (ChatMessage) -> Void,
         countChanges: ChangesStartAction?, deliveryActions: MessageDeliveryActions, onToggleTimeline: @escaping (String) -> Void,
         questionCard: @escaping (QuestionPrompt) -> QuestionContent, onRefreshCompaction: (() -> Void)? = nil,
         onBackgroundTap: @escaping () -> Void, historyEdgeStatus: [HistoryEdge.Kind: HistoryEdge.Status],
         canPrefetchOlderHistory: Bool, canLoadHistory: Bool,
         onLoadHistory: @escaping @MainActor (HistoryEdge.Kind) -> Task<Void, Never>?,
         onShowLatest: @escaping @MainActor () -> Void, onFirstContent: @escaping () -> Void, bottomBar: BottomBar?,
         sheets: TranscriptSheets) {
        self.items = items
        self.readingPosition = readingPosition
        self.rowPresentations = rowPresentations
        self.readingScope = readingScope
        self.retainedSurfaces = retainedSurfaces
        self.renderedMessages = renderedMessages
        self.forkBoundaries = forkBoundaries
        self.editBases = editBases
        self.scrollToRow = scrollToRow
        self.onFork = onFork
        self.onEditAsFork = onEditAsFork
        self.countChanges = countChanges
        self.deliveryActions = deliveryActions
        self.onToggleTimeline = onToggleTimeline
        self.questionCard = questionCard
        self.onRefreshCompaction = onRefreshCompaction
        self.onBackgroundTap = onBackgroundTap
        self.historyEdgeStatus = historyEdgeStatus
        self.canPrefetchOlderHistory = canPrefetchOlderHistory
        self.canLoadHistory = canLoadHistory
        self.onLoadHistory = onLoadHistory
        self.onShowLatest = onShowLatest
        self.onFirstContent = onFirstContent
        self.bottomBar = bottomBar
        self.sheets = sheets
        #if os(macOS)
        let saved = retainedSurfaces?.surface(for: readingPosition) as? AppKitTranscriptContainer
        saved?.presentation.restoreFollowing(readingPosition.isFollowingLatest)
        _nativePresentation = State(initialValue: saved?.presentation ?? TranscriptNativePresentation(readingPosition: readingPosition))
        #endif
    }

    var body: some View {
        let _ = PerfBuild.count("transcriptBody")
        ZStack {
            #if os(macOS)
            TranscriptViewport() { TranscriptPolicyContent { transcript } }
                .transition(.opacity)
            #else
            if items.isEmpty {
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: onBackgroundTap)
            } else if let container {
                transcript(in: container)
            }
            #endif
        }
        #if os(macOS)
        .transcriptCodeExportPresentation(presenter: nativePresentation.codeExport)
        #endif
    }

    #if os(iOS)
    private func transcript(in container: TranscriptScrollContainer) -> some View {
        let rows = container.rowProjection.rows(for: items)
        return TranscriptScrollSurface(container: container, rows: rows.map(rowInputs), items: items, presentations: rowPresentations,
            renderedMessages: renderedMessages, reservedBottom: bottomBarHeight, hasHistoryRoom: canPrefetchOlderHistory, events: events(of: container)) { inputs in
                AnyView(rowView(inputs.row))
            }
            .ignoresSafeArea()
            .modifier(TranscriptPreparation(container: container))
            .onChange(of: scrollToRow?.token, initial: true) { applyRowRequest(in: container) }
            .onChange(of: historyEdgeStatus) { container.setNeedsLayout() }
            .onChange(of: canLoadHistory) { container.setNeedsLayout() }
            .onChange(of: ObjectIdentifier(readingPosition), initial: true) {
                container.attach(readingPosition, scope: readingScope)
                onFirstContent()
                demandNearVisuals(around: container.visibility.visibleRowIDs, in: container.rowProjection.currentRows)
            }
            .overlay(alignment: .bottom) { transcriptBottomBar }
            .overlay(alignment: .bottomTrailing) {
                ScrollToBottomButton(visibility: container.visibility) { showLatest(in: container) }
            }
    }

    private func events(of container: TranscriptScrollContainer) -> TranscriptScrollEvents {
        TranscriptScrollEvents(
            needsHistory: { kind in
                guard canLoadHistory, historyEdgeStatus[kind] == nil else { return }
                _ = onLoadHistory(kind)
            },
            visibleRowsChanged: { visible, appeared in
                if animatesDecorations, !PerfBuild.isDisabled("reveal"), appeared.contains(where: { row in
                    guard let message = row.message, message.role == .codex else { return false }
                    return renderedMessages[message.id]?.isStreaming == true || renderedMessages.hasPendingWordHaptics(for: message.id)
                }) { HapticService.shared.prepareStreaming() }
                if appeared.contains(where: \.isMessage) { onFirstContent() }
                demandNearVisuals(around: visible, in: container.rowProjection.currentRows)
            },
            phaseChanged: { [htmlVisualSource] phase in
                recordFixtureScroll(phase)
                htmlVisualSource?.preparation.setInteracting(phase != .idle)
            },
            viewportChanged: { [htmlVisualSource] size in
                htmlVisualSource?.preparation.transcriptFit.observe(height: size.height, width: size.width)
            },
            followedGrowth: { showLatest(in: container) },
            backgroundTapped: onBackgroundTap)
    }

    private func showLatest(in container: TranscriptScrollContainer) {
        container.showLatest(animated: !reduceMotion)
        onShowLatest()
    }

    private func applyRowRequest(in container: TranscriptScrollContainer) {
        guard let request = scrollToRow, request.token != appliedRowRequest else { return }
        appliedRowRequest = request.token
        guard request.rowID != TranscriptAnchor.bottom else { return showLatest(in: container) }
        container.reveal(request.rowID, anchor: request.anchor, animated: request.motion == .animated && !reduceMotion)
    }
    #else
    private var transcript: some View {
        let allRows = rowProjection.rows(for: items)
        #if RC_PERF_HARNESS
        let rows = PerfBuild.mountCap.map { Array(allRows.suffix($0)) } ?? allRows
        #else
        let rows = allRows
        #endif
        let readyRowRequest = scrollToRow.flatMap { request in
            visibleHeight > 0 && request.token != appliedRowRequest
                && (request.rowID == TranscriptAnchor.bottom || rows.contains { $0.id == request.rowID })
                ? request.token : nil
        }
        return transcriptSurface(rows)
            .onChange(of: rows.map(\.id), initial: true) { _, ids in visibility.retainRows(Set(ids)) }
            .onChange(of: readyRowRequest, initial: true) { _, token in
                if token != nil { applyRowRequest() }
            }
            .task(id: historyRead?.id) {
                guard let read = historyRead else { return }
                await read.task.value
                guard !Task.isCancelled, historyRead?.id == read.id else { return }
                historyRead?.isLoaded = true
            }
            .onChange(of: historyRead?.isLoaded == true) { _, loaded in
                if loaded { settleHistoryRead() }
            }
            .onChange(of: historyEdgeStatus) { demandHistory() }
            .onChange(of: isRunwayShort) { demandHistory() }
            .onChange(of: canLoadHistory) { _, canLoad in
                if canLoad { demandHistory() }
            }
            .overlay(alignment: .bottom) { transcriptBottomBar }
            .overlay(alignment: .bottomTrailing) {
                ScrollToBottomButton(visibility: visibility, action: scrollToBottom)
            }
            .onDisappear { native.suspend() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { native.suspend() } else { native.resume() }
            }
            .modifier(NativeTranscriptVisibility(native: native))
    }

    private func transcriptSurface(_ rows: [TranscriptRow]) -> some View {
        let actions = nativePresentation.actions
        let _ = actions.bind(openAttachment: { [sheets] in sheets.attachment = $0 },
            loadHistory: { edge in
                follow.readHistory()
                loadHistory(edge)
            },
            toggleTimeline: { [read = $historyRead, follow, native, onToggleTimeline] jobID, rowID in
                read.wrappedValue = nil
                follow.revealRow()
                native.scrollTo(id: rowID, anchor: nil, animated: false, completion: {})
                onToggleTimeline(jobID)
            }, onFork: onFork, onEditAsFork: onEditAsFork, countChanges: countChanges?.select, deliveryActions: deliveryActions,
            refreshCompaction: onRefreshCompaction)
        return AppKitTranscriptScrollView(presentation: nativePresentation, retention: retainedSurfaces, readingPosition: readingPosition, rowPresentations: rowPresentations, readingScope: readingScope,
            rows: rows.map(rowInputs), renderedMessages: renderedMessages, reservedBottom: bottomBarHeight,
            isFollowingLatest: { follow.isFollowingLatest },
            onEvent: nativeEvent,
            onNavigate: { navigation in
                historyRead = nil
                if navigation == .end {
                    follow.followLatest()
                    onShowLatest()
                } else {
                    follow.readHistory()
                }
            }) { inputs in
                nativeRow(inputs.row)
            }
    }

    private func nativeRow(_ row: TranscriptRow) -> some View {
        PerfBuild.count("transcriptRowBody")
        let content = rowView(row)
        return TranscriptRowLayout { content }
            .environment(\.transcriptRowVisibility, TranscriptRowVisibility(rowID: row.id, visibility: visibility))
            #if RC_PERF_HARNESS
            .accessibilityHidden(PerfBuild.isDisabled("accessibility"))
            #endif
    }

    private func nativeEvent(_ event: TranscriptNativeEvent) {
        switch event {
        case .geometry(let geometry):
            PerfBuild.count("transcriptGeometryActions")
            if visibleHeight != geometry.height { visibleHeight = geometry.height }
            if let width = geometry.columnWidth {
                htmlVisualSource?.preparation.transcriptFit.observe(height: geometry.height, width: Double(width))
                htmlVisualSource?.preparation.updateLayoutContext { $0.width = width }
            }
            if isNearTop != geometry.isNearTop { isNearTop = geometry.isNearTop }
            if let runwayIsShort = geometry.isRunwayShort {
                let isShort = geometry.isNearTop || runwayIsShort
                if isRunwayShort != isShort {
                    PerfBuild.count("updateRunway")
                    isRunwayShort = isShort
                }
            }
            if let isFar = geometry.isFarFromLatest { visibility.setFarFromLatest(isFar) }
        case .visibility(let ids):
            let previous = visibility.visibleRowIDs
            guard ids != previous else { return }
            PerfBuild.count("visibleRowsChanged")
            let appeared = ids.subtracting(previous)
            visibility.setVisibleRowIDs(ids)
            if appeared.contains(where: { rowProjection.row(for: $0)?.isMessage == true }) { onFirstContent() }
            if ids.symmetricDifference(previous).contains(where: { rowProjection.row(for: $0)?.isHistoryEdge == true }) {
                demandHistory()
            }
            demandNearVisuals(around: ids, in: rowProjection.currentRows)
        case .phase(let phase, let atBottom):
            phaseChanged(phase, atBottom: atBottom)
        case .userMoved(let atBottom):
            follow.userScrollMoved(atBottom: atBottom)
        case .userCancelled:
            follow.cancelUserScroll()
        }
    }

    private func phaseChanged(_ phase: ScrollPhase, atBottom: Bool) {
        recordFixtureScroll(phase)
        visibility.setScrollPhase(phase)
        switch phase {
        case .tracking, .interacting:
            if historyRead != nil { historyRead = nil }
            follow.beginUserScroll()
        case .decelerating:
            follow.beginUserScroll()
        case .idle:
            if follow.endUserScroll(at: atBottom ? .latest : .reading, of: items) {
                native.latest(animated: false)
            }
        default: break
        }
    }
    #endif

    private func recordFixtureScroll(_ phase: ScrollPhase) {
        PerfBuild.count("phase.\(phase)")
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-html-visual-fixture") else { return }
        AppLogger(category: "HTMLVisual").notice("html visual fixture scroll phase=\(String(describing: phase)) uptime=\(ProcessInfo.processInfo.systemUptime)")
        #if os(iOS)
        AppPerformanceDiagnostics.pointsOfInterest.emitEvent("HTMLVisualFixtureScroll",
            "phase=\(String(describing: phase), privacy: .public) uptime=\(ProcessInfo.processInfo.systemUptime, privacy: .public) lowPower=\(energyPolicy.isLowPowerModeEnabled, privacy: .public) thermal=\(energyPolicy.thermalState.rawValue, privacy: .public)")
        #else
        AppPerformanceDiagnostics.pointsOfInterest.emitEvent("HTMLVisualFixtureScroll",
            "phase=\(String(describing: phase), privacy: .public) uptime=\(ProcessInfo.processInfo.systemUptime, privacy: .public)")
        #endif
        #endif
    }

    private var transcriptBottomBar: some View {
        ZStack {
            if let bottomBar {
                bottomBar
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .animation(AppControlMotion.move, value: bottomBar != nil)
    }

    #if os(iOS)
    private var animatesDecorations: Bool {
        energyPolicy.animatesDecorations(sceneActive: scenePhase == .active, visible: surfaceVisibility.isVisible, reduceMotion: reduceMotion)
    }

    #endif

    private func demandNearVisuals(around visible: Set<String>, in rows: [TranscriptRow]) {
        guard let html = htmlVisualSource else { return }
        guard let first = rows.firstIndex(where: { visible.contains($0.id) }),
              let last = rows.lastIndex(where: { visible.contains($0.id) }) else { return }
        let outward = (1...TranscriptRow.nearVisualRows).flatMap { [first - $0, last + $0] }.filter { rows.indices.contains($0) }
        let near = (Array(first...last) + outward).map { rows[$0] }
        html.preparation.updateNear(renderedMessages.htmlVisualReferences(in: near), documents: html.documents)
    }

    #if os(macOS)
    private func demandHistory() {
        let span = PerfBuild.span("chat.history"); defer { span.end() }
        PerfBuild.count("demandHistory")
        let rows = rowProjection.currentRows
        for row in rows {
            guard case .content(.historyEdge(let edge)) = row.kind, visibility.visibleRowIDs.contains(row.id) else { continue }
            requestHistory(edge)
        }
        guard !follow.isFollowingLatest, isRunwayShort, canPrefetchOlderHistory,
              case .content(.historyEdge(let edge)) = rows.first?.kind, edge.kind == .older else { return }
        requestHistory(edge)
    }

    private func requestHistory(_ edge: HistoryEdge) {
        guard historyRead == nil, historyEdgeStatus[edge.kind] == nil else { return }
        loadHistory(edge)
    }

    private func settleHistoryRead() {
        guard historyRead != nil else { return }
        historyRead = nil
        demandHistory()
    }

    private func loadHistory(_ edge: HistoryEdge) {
        guard historyRead == nil, historyEdgeStatus[edge.kind] != .loading, let task = onLoadHistory(edge.kind) else { return }
        historyRead = TranscriptHistoryRead(edge: edge, task: task)
    }

    private func applyRowRequest() {
        guard let request = scrollToRow else { return }
        if request.rowID == TranscriptAnchor.bottom {
            appliedRowRequest = request.token
            scrollToBottom()
            return
        }
        historyRead = nil
        follow.revealRow()
        native.scrollTo(id: request.rowID, anchor: request.anchor,
                        animated: request.motion == .animated && !reduceMotion) {
            appliedRowRequest = request.token
        }
    }

    private func scrollToBottom() {
        historyRead = nil
        scrollHalt.stop()
        follow.followLatest()
        onShowLatest()
        native.latest(animated: !reduceMotion)
    }
    #endif

    private func rowInputs(_ row: TranscriptRow) -> TranscriptRowInputs {
        let message = row.actionTarget?.message ?? row.message
        let status: HistoryEdge.Status? = if case .content(.historyEdge(let edge)) = row.kind {
            historyEdgeStatus[edge.kind]
        } else { nil }
        return TranscriptRowInputs(row: row, isForkable: message.map { forkBoundaries[$0.id] != nil } ?? false,
                                   isEditable: message.map { editBases[$0.id] != nil } ?? false,
                                   countsChanges: message.map { countsChanges(from: $0) } ?? false, edgeStatus: status,
                                   canSendQueuedMessage: message?.delivery == .queued && deliveryActions.sendNow != nil,
                                   isSearchHighlighted: scrollToRow?.highlightedRowID == row.id)
    }

    private func rowView(_ row: TranscriptRow) -> some View {
        rowContent(row).padding(row.contentInsets)
    }

    @ViewBuilder
    private func rowContent(_ row: TranscriptRow) -> some View {
        switch row.kind {
        case .activity(let event, let isLast):
            TimelineEventRow(event: event, isLast: isLast)
                .accessibilityIdentifier(row.id)
        case .content(let item):
            contentRow(item)
        }
    }

    private func textSelectionAction(for message: ChatMessage) -> ((String) -> Void)? {
        #if os(iOS)
        return { [sheets] text in
            sheets.selection = TranscriptTextSelection(id: message.id, text: text)
        }
        #else
        return nil
        #endif
    }

    @ViewBuilder private func contentRow(_ item: ChatStreamItem) -> some View {
        switch item {
        case .historyEdge(let edge):
            #if os(macOS)
            let load: (HistoryEdge) -> Void = { [actions = nativePresentation.actions] in actions.loadHistory($0) }
            #else
            let load = { (edge: HistoryEdge) in
                container?.follow.readHistory()
                _ = onLoadHistory(edge.kind)
            }
            #endif
            TranscriptHistoryEdgeRow(edge: edge, status: historyEdgeStatus[edge.kind]) {
                HapticService.shared.play(.buttonPress)
                load(edge)
            }
        #if os(iOS)
        case .message(let message) where message.visualReplyPart == nil:
            messageRow(message)
        #endif
        case .message(let message):
            messageRow(message).modifier(actionStrip(for: item))
        case .agentInput(let row):
            AgentInputView(row: row)
        case .question(let prompt):
            questionCard(prompt)
            .frame(maxWidth: .infinity, alignment: .leading)
        case .activity(let event):
            TimelineEventRow(event: event, isLast: true)
                .accessibilityIdentifier(item.id)
        case .timeline(let timeline):
            #if os(macOS)
            let toggle = { [actions = nativePresentation.actions] in
                actions.toggleTimeline(timeline.id, rowID: item.id)
            }
            #else
            let toggle = { [onToggleTimeline] in onToggleTimeline(timeline.id) }
            #endif
            AgentTimelineHeader(timeline: timeline, onToggle: toggle)
            .frame(maxWidth: .infinity, alignment: .leading)
        case .replyEdits(let edits):
            ReplyEditsView(edits: edits)
        case .turnOutcome(let outcome):
            TurnOutcomeRow(outcome: outcome)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .viewedImages(_, let images):
            ViewedImageStrip(images: images)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .viewedDocument(let media):
            Link(destination: URL(fileURLWithPath: media.path)) {
                Label(media.caption, systemImage: "doc")
                    .scaledFont(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
                .frame(maxWidth: .infinity, alignment: .leading)
        case .visual(let visual):
            VStack(alignment: .leading, spacing: 0) {
                VisualTranscriptRow(row: visual)
                    .environment(\.transcriptBlockIndex, 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let edits = visual.replyEdits { ReplyEditsView(edits: edits) }
            }
            .modifier(actionStrip(for: item, visual: visual))
        case .compaction(let marker):
            #if os(macOS)
            let refresh: (() -> Void)? = onRefreshCompaction == nil ? nil : { [actions = nativePresentation.actions] in
                actions.refreshCompaction()
            }
            #else
            let refresh = onRefreshCompaction
            #endif
            CompactionDivider(marker: marker, refresh: refresh)
        case .harnessSwitch(let marker):
            HarnessSwitchDivider(marker: marker)
        }
    }

    private func countsChanges(from message: ChatMessage) -> Bool {
        guard let countChanges, forkBoundaries[message.id]?.isTurnEnd == true else { return false }
        return message.canonicalTurnID != countChanges.startTurnID
    }

    private func messageActions(for message: ChatMessage) -> MessageActions {
        #if os(macOS)
        let fork: (ChatMessage) -> Void = { [actions = nativePresentation.actions] in actions.fork($0) }
        let edit: (ChatMessage) -> Void = { [actions = nativePresentation.actions] in actions.editAsFork($0) }
        let count: (ChatMessage) -> Void = { [actions = nativePresentation.actions] in actions.countChanges($0) }
        #else
        let fork = onFork
        let edit = onEditAsFork
        let count: (ChatMessage) -> Void = { [countChanges] in countChanges?.select($0) }
        #endif
        return MessageActions(fork: forkBoundaries[message.id] != nil ? fork : nil,
                              edit: editBases[message.id] != nil ? edit : nil,
                              count: countsChanges(from: message) ? count : nil,
                              selectText: textSelectionAction(for: message))
    }

    private func actionStrip(for item: ChatStreamItem, visual: VisualRow? = nil) -> MessageActionStrip {
        MessageActionStrip(controls: item.actionTarget.map { target in
            MessageActionControls(target: target, visual: visual, renderedMessages: renderedMessages,
                                  actions: messageActions(for: target.message))
        })
    }

    private func messageRow(_ message: ChatMessage) -> some View {
        let source: ChatMessage = if case .last(let reply) = message.visualReplyPart { reply.message } else { message }
        let actions = messageActions(for: source)
        #if os(macOS)
        let delivery = nativePresentation.actions.deliveryActions
        let attachment: (MessageAttachment) -> Void = { [actions = nativePresentation.actions] in actions.openAttachment($0) }
        #else
        let delivery = deliveryActions
        let attachment: (MessageAttachment) -> Void = { [sheets] in sheets.attachment = $0 }
        #endif
        return VStack(alignment: .leading, spacing: 0) {
            ChatBubble(
                message: message,
                renderedMessages: renderedMessages,
                onFork: actions.fork.map { fork in { _ in fork(source) } },
                onEditAsFork: actions.edit,
                onCountChanges: actions.count.map { count in { _ in count(source) } },
                deliveryActions: message.delivery == .queued || message.delivery == .notSent ? delivery : nil,
                onSelectText: actions.selectText,
                onOpenAttachment: attachment
            )
            .frame(
                maxWidth: .infinity,
                alignment: message.role == .user ? .trailing : .leading
            )
            if let edits = message.replyEdits { ReplyEditsView(edits: edits) }
        }
    }

}

/// Identifies one scroll request; equal requests are ignored, so every request gets a new token.
struct TranscriptRowRequest: Equatable {
    let rowID: String
    let token = UUID()
    let anchor: UnitPoint
    let motion: Motion
    var highlighted = false

    var highlightedRowID: String? { highlighted ? rowID : nil }

    enum Motion: Equatable { case animated, instant }
}

private struct ScrollToBottomButton: View {
    let visibility: TranscriptVisibility
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if visibility.isFarFromLatest {
                Button {
                    HapticService.shared.play(.disclosure)
                    action()
                } label: {
                    Image(systemName: "arrow.down")
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(Color.appLabel)
                        .scaledFont(TypeMetrics.symbol(20, weight: .semibold))
                        .scaledFrame(width: ControlMetrics.minimumTarget, height: ControlMetrics.minimumTarget + 6)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .appGlass(in: .capsule, interactive: true)
                .accessibilityLabel("Scroll to latest message")
                .transcriptPerfFeature("tooltips") { $0.tooltip("Scroll to latest message") }
                .accessibilityIdentifier("transcript-jump-to-latest")
                .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .padding(.trailing, 16)
        .padding(.bottom, 8)
        .animation(AppControlMotion.move, value: visibility.isFarFromLatest)
    }
}

@MainActor
@Observable
final class TranscriptFollow {
    @ObservationIgnored private var state: TranscriptFollowState
    private(set) var isFollowingLatest: Bool

    init(isFollowingLatest: Bool) {
        var state = TranscriptFollowState()
        if !isFollowingLatest { state.readHistory() }
        self.state = state
        self.isFollowingLatest = state.isFollowingLatest
    }

    var isUserScrolling: Bool { state.isUserScrolling }
    var waitsForGrowth: Bool { state.waitsForGrowth }

    func beginUserScroll() { state.beginUserScroll() }
    func cancelUserScroll() {
        if isFollowingLatest { followLatest() } else { revealRow() }
    }
    func userScrollMoved(atBottom: Bool) { apply { $0.userScrollMoved(atBottom: atBottom) } }
    func readHistory() { apply { $0.readHistory() } }
    func revealRow() { apply { $0.revealRow() } }
    func followLatest() { apply { $0.followLatest() } }

    func endUserScroll(at destination: TranscriptFollowState.Rest, of items: [ChatStreamItem]) -> Bool {
        apply { $0.endUserScroll(at: destination, of: items) }
    }

    private func apply<Result>(_ operation: (inout TranscriptFollowState) -> Result) -> Result {
        let result = operation(&state)
        if isFollowingLatest != state.isFollowingLatest { isFollowingLatest = state.isFollowingLatest }
        return result
    }
}

#if os(macOS)
private struct NativeTranscriptVisibility: ViewModifier {
    let native: TranscriptNativeEndpoint
    @Environment(\.surfaceVisibility) private var surfaceVisibility

    func body(content: Content) -> some View {
        content.onChange(of: surfaceVisibility.isVisible) { _, visible in
            if !visible { native.suspend() } else { native.resume() }
        }
    }
}
#endif

enum TranscriptAnchor {
    static let bottom = "transcript-bottom"
}

@MainActor
@Observable
final class TranscriptVisibility {
    @ObservationIgnored private var rowStates: [String: TranscriptRowVisibilityState] = [:]
    @ObservationIgnored private(set) var visibleRowIDs: Set<String> = []
    private(set) var isFarFromLatest = false
    var isAttached = true
    @ObservationIgnored private var scrollPhase = ScrollPhase.idle
    @ObservationIgnored fileprivate private(set) var hasScrolled = false
    @ObservationIgnored private var motion: MotionSignpost?

    fileprivate func rowState(for id: String) -> TranscriptRowVisibilityState {
        if let state = rowStates[id] { return state }
        let state = TranscriptRowVisibilityState()
        state.update(visible: visibleRowIDs.contains(id), phase: scrollPhase)
        rowStates[id] = state
        return state
    }

    func retainRows(_ ids: Set<String>) {
        for id in rowStates.keys where !ids.contains(id) {
            rowStates.removeValue(forKey: id)?.update(visible: false, phase: scrollPhase)
        }
    }

    func setVisibleRowIDs(_ ids: Set<String>) {
        guard ids != visibleRowIDs else { return }
        let changed = ids.symmetricDifference(visibleRowIDs)
        visibleRowIDs = ids
        for id in changed { rowStates[id]?.update(visible: ids.contains(id), phase: scrollPhase) }
    }

    func setScrollPhase(_ phase: ScrollPhase) {
        guard phase != scrollPhase else { return }
        scrollPhase = phase
        hasScrolled = true
        signpostMotion(phase)
        for id in visibleRowIDs { rowStates[id]?.update(visible: true, phase: phase) }
    }

    private func signpostMotion(_ phase: ScrollPhase) {
        guard phase != .idle, phase != .tracking else { return endMotion() }
        guard motion == nil else { return }
        motion = .transcriptScroll()
    }

    private func endMotion() {
        motion?.end()
        motion = nil
    }

    func setFarFromLatest(_ isFar: Bool) {
        if isFar != isFarFromLatest { isFarFromLatest = isFar }
    }
}

struct TranscriptRowInputs: Equatable {
    let row: TranscriptRow
    let isForkable: Bool
    let isEditable: Bool
    let countsChanges: Bool
    let edgeStatus: HistoryEdge.Status?
    let canSendQueuedMessage: Bool
    var isSearchHighlighted = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row.id == rhs.row.id && lhs.row.revision == rhs.row.revision && lhs.isForkable == rhs.isForkable
            && lhs.isEditable == rhs.isEditable && lhs.countsChanges == rhs.countsChanges && lhs.edgeStatus == rhs.edgeStatus
            && lhs.canSendQueuedMessage == rhs.canSendQueuedMessage && lhs.isSearchHighlighted == rhs.isSearchHighlighted
    }
}

struct ChangesStartAction {
    let startTurnID: String?
    let select: (ChatMessage) -> Void
}

/// Activity remains a sibling scroll target even when a message splits its section.
struct TranscriptRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case content(ChatStreamItem)
        case activity(JobTimelineEvent, isLast: Bool)
    }

    let id: String
    let kind: Kind
    fileprivate(set) var revision: UInt64 = 0

    private init(kind: Kind) {
        self.kind = kind
        id = switch kind {
        case .content(let item): item.id
        case .activity(let event, _): ChatStreamItem.activityRowID(eventID: event.id)
        }
    }

    var verticalPadding: CGFloat {
        let insets = contentInsets
        return insets.top + insets.bottom
    }

    var contentInsets: EdgeInsets {
        let inset = TranscriptLayout.rowInset
        switch kind {
        case .activity(_, let isLast):
            return EdgeInsets(top: 0, leading: 0, bottom: isLast ? inset : 0, trailing: 0)
        case .content(.timeline(let timeline)) where timeline.isExpanded && !timeline.events.isEmpty:
            return EdgeInsets(top: inset, leading: 0, bottom: 0, trailing: 0)
        case .content:
            return EdgeInsets(top: inset, leading: 0, bottom: inset, trailing: 0)
        }
    }

    static func content(_ item: ChatStreamItem) -> Self { Self(kind: .content(item)) }

    static func activity(_ event: JobTimelineEvent, isLast: Bool) -> Self {
        Self(kind: .activity(event, isLast: isLast))
    }

    var startsTurn: Bool {
        if case .content(.agentInput) = kind { return true }
        if case .content(.message(let message)) = kind { return message.role == .user }
        return false
    }

    var isReadingTarget: Bool {
        switch kind {
        case .activity, .content(.activity), .content(.message), .content(.agentInput), .content(.question), .content(.compaction), .content(.visual): true
        default: false
        }
    }

    var isHistoryEdge: Bool {
        if case .content(.historyEdge) = kind { return true }
        return false
    }

    var actionTarget: MessageActionTarget? {
        if case .content(let item) = kind { return item.actionTarget }
        return nil
    }

    var isMessage: Bool { message != nil }

    var message: ChatMessage? {
        if case .content(.message(let message)) = kind { return message }
        return nil
    }

    static let nearVisualRows = 16
    private static let batchBudget = 160_000
    private static let rowCost = 150

    var mountCost: Int {
        if case .content(.message(let message)) = kind { return Self.rowCost + message.text.utf8.count }
        return Self.rowCost
    }

    static func runwayIsShort(turns: Int, cost: Int) -> Bool {
        turns < HistoryEdgeReader.turnBatch / 2 && cost < batchBudget / 2
    }

    static func make(_ items: [ChatStreamItem]) -> [Self] {
        var rows: [Self] = []
        rows.reserveCapacity(items.count)
        for item in items {
            rows.append(.content(item))
            guard case .timeline(let timeline) = item, timeline.isExpanded else { continue }
            for (index, event) in timeline.events.enumerated() {
                rows.append(.activity(event, isLast: index == timeline.events.count - 1))
            }
        }
        return rows
    }
}

@MainActor
final class TranscriptRowProjection {
    private static let logger = AppLogger(category: "Transcript")
    private static var latestRevision: UInt64 = 0
    private var items: [ChatStreamItem] = []
    private var itemRevisions: [UInt64] = []
    private(set) var currentRows: [TranscriptRow] = []
    private var positions: [String: Int] = [:]

    func row(for id: String) -> TranscriptRow? {
        positions[id].map { currentRows[$0] }
    }

    func rows(for items: [ChatStreamItem]) -> [TranscriptRow] {
        guard !items.span.isIdentical(to: self.items.span) else { return currentRows }
        let revisions = revisions(of: items)
        if revisions != itemRevisions {
            self.items = items
            itemRevisions = revisions
            PerfBuild.count("transcriptRowProjections")
            var rows = TranscriptRow.make(items)
            var positions: [String: Int] = [:]
            var item = -1
            for position in rows.indices {
                if case .content = rows[position].kind { item += 1 }
                rows[position].revision = revisions[item]
                guard positions.updateValue(position, forKey: rows[position].id) == nil else {
                    PerfBuild.count("transcriptProjectionRejected")
                    Self.logger.error("Rejected transcript projection with duplicate row identities")
                    return currentRows
                }
            }
            currentRows = rows
            self.positions = positions
        } else {
            self.items = items
        }
        return currentRows
    }

    private func revisions(of items: [ChatStreamItem]) -> [UInt64] {
        var previousPositions: [String: Int]?
        return items.indices.map { position in
            let item = items[position]
            var previous = self.items.indices.contains(position) && self.items[position].id == item.id ? position : nil
            if previous == nil {
                let lookup = previousPositions ?? Dictionary(
                    self.items.indices.map { (self.items[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
                previousPositions = lookup
                previous = lookup[item.id]
            }
            if let previous, self.items[previous] == item { return itemRevisions[previous] }
            Self.latestRevision += 1
            return Self.latestRevision
        }
    }
}

#if os(macOS)
private struct TranscriptPolicyContent<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        let _ = PerfBuild.count("transcriptPolicyBody")
        content()
    }
}
#endif

#if os(macOS)
/// One explicit page action. User scrolling, a new row request, or leaving the
/// transcript cancels its restoration; saved targets retain identity and alignment.
private struct TranscriptHistoryRead: Identifiable {
    let id = UUID()
    let edge: HistoryEdge
    let task: Task<Void, Never>
    var isLoaded = false
}
#endif

private struct TurnOutcomeRow: View {
    let outcome: TurnOutcome

    #if os(macOS)
    @Environment(\.transcriptSurfaceActivity) private var surfaceActivity
    #endif

    var body: some View {
        #if os(macOS)
        let _ = surfaceActivity?.recordBody()
        #endif
        Label(text, systemImage: symbol)
            .scaledFont(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("transcript-\(ChatStreamItem.turnOutcome(outcome).id)")
    }

    private var text: String {
        switch outcome.kind {
        case .failed(let message): message ?? "The agent stopped with an error."
        case .noReply: "The agent finished without a reply."
        }
    }

    private var symbol: String {
        switch outcome.kind {
        case .failed: "exclamationmark.triangle"
        case .noReply: "ellipsis.bubble"
        }
    }
}

private struct TranscriptHistoryEdgeRow: View {
    let edge: HistoryEdge
    let status: HistoryEdge.Status?
    let retry: () -> Void

    #if os(macOS)
    @Environment(\.transcriptSurfaceActivity) private var surfaceActivity
    #endif

    var body: some View {
        #if os(macOS)
        let _ = surfaceActivity?.recordBody()
        #endif
        ZStack {
            switch status {
            case .loading:
                ProgressView()
            case .failed:
                HStack(spacing: 12) {
                    Text(edge.kind == .newer ? "Couldn’t load later messages" : "Couldn’t load earlier messages")
                        .foregroundStyle(.secondary)
                    Button("Retry", action: retry)
                }
                .scaledFont(.callout)
            case nil:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, minHeight: ControlMetrics.minimumTarget)
        .accessibilityIdentifier("transcript-\(edge.id)")
    }
}

struct TranscriptTextSelection: Identifiable {
    let id: UUID
    let text: String
}

@MainActor
@Observable
fileprivate final class TranscriptRowVisibilityState {
    private(set) var isVisible = false
    private(set) var isScrolling = false
    private(set) var isMoving = false

    fileprivate func update(visible: Bool, phase: ScrollPhase) {
        let scrolling = phase != .idle
        let moving = scrolling && phase != .tracking
        if isScrolling != scrolling { isScrolling = scrolling }
        if isMoving != moving { isMoving = moving }
        if isVisible != visible {
            PerfBuild.count("row.visible")
            isVisible = visible
        }
    }
}

struct TranscriptRowVisibility: Equatable {
    private let state: TranscriptRowVisibilityState
    private let transcript: TranscriptVisibility

    @MainActor init(rowID: String, visibility: TranscriptVisibility) {
        state = visibility.rowState(for: rowID)
        transcript = visibility
    }

    @MainActor var hasScrolled: Bool { transcript.hasScrolled }

    @MainActor var isAttached: Bool { transcript.isAttached }
    @MainActor var isVisible: Bool { state.isVisible }
    @MainActor var isScrolling: Bool { state.isScrolling }
    @MainActor var isMoving: Bool { state.isMoving }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.state === rhs.state }
}

extension EnvironmentValues {
    @Entry var transcriptRowVisibility: TranscriptRowVisibility?
}
