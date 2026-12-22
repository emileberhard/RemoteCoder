import OSLog
import SwiftUI

/// The scroll view mounts with its first content so the initial bottom anchor
/// applies to messages rather than an empty placeholder.
/// The bounded layout stays eager: lazy height estimates previously stranded
/// bottom-anchored transcripts in blank space beyond tall Markdown rows.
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
    @State private var visibleHeight: CGFloat = 0
    let bottomBar: BottomBar?
    @InterfaceScaledMetric(relativeTo: .footnote) private var bottomBarHeight = StatusPillMetrics.rowHeight

    #if os(macOS)
    @State private var nativePresentation: TranscriptNativePresentation
    private var follow: TranscriptFollow { nativePresentation.follow }
    private var visibility: TranscriptVisibility { nativePresentation.visibility }
    private var native: TranscriptNativeEndpoint { nativePresentation.endpoint }
    private var scrollHalt: TranscriptScrollHalt { nativePresentation.halt }
    private var rowProjection: TranscriptRowProjection { nativePresentation.rowProjection }
    #else
    @Environment(TranscriptPosition.self) private var position
    @Environment(\.transcriptScroll) private var container
    private var follow: TranscriptFollow { container?.follow ?? position.follow }
    private var visibility: TranscriptVisibility { container?.visibility ?? position.visibility }
    private var rowProjection: TranscriptRowProjection { container?.rowProjection ?? position.rowProjection }
    @State private var animatedScrollEnd: Task<Void, Never>?
    #endif
    @Environment(\.htmlVisualSource) private var htmlVisualSource
    @State private var isNearTop = false
    @State private var isRunwayShort = false
    @State private var appliedRowRequest: UUID?
    @State private var historyRead: TranscriptHistoryRead?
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
                hostedTranscript(container)
            } else {
                transcript
            }
            #endif
        }
        #if os(macOS)
        .transcriptCodeExportPresentation(presenter: nativePresentation.codeExport)
        #endif
    }

    #if os(iOS)
    private func hostedTranscript(_ container: TranscriptScrollContainer) -> some View {
        let rows = rowProjection.rows(for: items)
        return TranscriptScrollSurface(container: container, rows: rows.map(rowInputs), items: items, presentations: rowPresentations,
            renderedMessages: renderedMessages, reservedBottom: bottomBarHeight, hasHistoryRoom: canPrefetchOlderHistory, events: hostedEvents(container)) { inputs in
                AnyView(rowView(inputs.row))
            }
            .ignoresSafeArea()
            .modifier(TranscriptPreparation(container: container))
            .onChange(of: scrollToRow?.token, initial: true) { revealHostedRow(in: container) }
            .onChange(of: historyEdgeStatus) { container.setNeedsLayout() }
            .onChange(of: canLoadHistory) { container.setNeedsLayout() }
            .onChange(of: ObjectIdentifier(readingPosition), initial: true) {
                onFirstContent()
                demandNearVisuals()
            }
            .overlay(alignment: .bottom) { transcriptBottomBar }
            .overlay(alignment: .bottomTrailing) {
                ScrollToBottomButton(visibility: visibility) { showHostedLatest(in: container) }
            }
    }

    private func hostedEvents(_ container: TranscriptScrollContainer) -> TranscriptScrollEvents {
        TranscriptScrollEvents(
            needsHistory: { kind in
                guard canLoadHistory, historyEdgeStatus[kind] == nil else { return }
                _ = onLoadHistory(kind)
            },
            visibleRowsChanged: { _, appeared in
                if animatesDecorations, !PerfBuild.isDisabled("reveal"), appeared.contains(where: { row in
                    guard let message = row.message, message.role == .codex else { return false }
                    return renderedMessages[message.id]?.isStreaming == true || renderedMessages.hasPendingWordHaptics(for: message.id)
                }) { HapticService.shared.prepareStreaming() }
                if appeared.contains(where: \.isMessage) { onFirstContent() }
                demandNearVisuals()
            },
            phaseChanged: { [htmlVisualSource] phase in htmlVisualSource?.preparation.setInteracting(phase != .idle) },
            viewportChanged: { [htmlVisualSource] size in
                htmlVisualSource?.preparation.transcriptFit.observe(height: size.height, width: size.width)
            },
            followedGrowth: { showHostedLatest(in: container) },
            backgroundTapped: onBackgroundTap)
    }

    private func showHostedLatest(in container: TranscriptScrollContainer) {
        container.showLatest(animated: !reduceMotion)
        onShowLatest()
    }

    private func revealHostedRow(in container: TranscriptScrollContainer) {
        guard let request = scrollToRow, request.token != appliedRowRequest else { return }
        appliedRowRequest = request.token
        guard request.rowID != TranscriptAnchor.bottom else { return showHostedLatest(in: container) }
        container.reveal(request.rowID, anchor: request.anchor, animated: request.motion == .animated && !reduceMotion)
    }
    #endif

    private var transcript: some View {
        let allRows = rowProjection.rows(for: items)
        #if os(macOS)
        #if RC_PERF_HARNESS
        let rows = PerfBuild.mountCap.map { Array(allRows.suffix($0)) } ?? allRows
        #else
        let rows = allRows
        #endif
        #else
        let start = mountedStart(of: allRows)
        #if RC_PERF_HARNESS
        let rows = PerfBuild.mountCap.map { Array(mountedRows(from: start, of: allRows).suffix($0)) } ?? mountedRows(from: start, of: allRows)
        #else
        let rows = mountedRows(from: start, of: allRows)
        #endif
        #endif
        let readyRowRequest = scrollToRow.flatMap { request in
            visibleHeight > 0 && request.token != appliedRowRequest
                && (request.rowID == TranscriptAnchor.bottom || rows.contains { $0.id == request.rowID })
                ? request.token : nil
        }
        return transcriptSurface(rows)
            #if os(iOS)
            .modifier(TranscriptRevealTask(position: position, isRunwayShort: isRunwayShort, hasEarlierRows: start > 0,
                                           isLoadingOlder: isLoadingOlder, action: revealEarlierRows))
            #endif
            .onChange(of: rows.map(\.id), initial: true) { _, ids in
                let mounted = Set(ids)
                #if os(iOS)
                position.didMount(mounted)
                #else
                visibility.retainRows(mounted)
                #endif
            }
            #if os(iOS)
            .onChange(of: visualPlacements(in: rows)) { before, after in
                preserveReadingAfterFold(from: before, to: after, in: rows)
            }
            .task(id: scrollToRow?.token) { await revealRequestedRow() }
            #endif
            .onChange(of: readyRowRequest, initial: true) { _, token in
                if token != nil { applyRowRequest() }
            }
            #if os(iOS)
            .onChange(of: TranscriptRow.exceedsFollowingBudget(rows)) { _, exceeds in
                if exceeds, follow.isFollowingLatest { trimHistory() }
            }
            .onChange(of: allRows.first(where: \.isMessage)?.id) { _, firstMessageID in
                position.receivedFirstMessage(firstMessageID)
            }
            #endif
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
            #if os(iOS)
            .onChange(of: start) {
                updateRunway(rows)
                demandHistory()
            }
            #endif
            .overlay(alignment: .bottom) { transcriptBottomBar }
            .overlay(alignment: .bottomTrailing) {
                ScrollToBottomButton(visibility: visibility, action: scrollToBottom)
            }
            #if os(macOS)
            .onDisappear { native.suspend() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { native.suspend() } else { native.resume() }
            }
            .modifier(NativeTranscriptVisibility(native: native))
            #endif
    }

    @ViewBuilder
    private func transcriptSurface(_ rows: [TranscriptRow]) -> some View {
        #if os(macOS)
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
        AppKitTranscriptScrollView(presentation: nativePresentation, retention: retainedSurfaces, readingPosition: readingPosition, rowPresentations: rowPresentations, readingScope: readingScope,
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
        #else
        ScrollView {
            transcriptRows(rows)
                .modifier(TranscriptDecorationAnimations(follow: follow, latestRowID: rows.last?.id, expandedTimelineIDs: expandedTimelineIDs))
                .transcriptPerfFeature("scrollTargets") { $0.scrollTargetLayout() }
                .background(alignment: .top) {
                    TranscriptScrollInteractionAnchor(interaction: position.interaction)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
                .modifier(TranscriptColumn())
                .padding(.top, 12)
                .coordinateSpace(name: TranscriptAnchor.content)
        }
        .transcriptPerfFeature("scrollPosition") { $0.modifier(TranscriptPositionBinding(position: position)) }
        .transcriptPerfFeature("visibility") { view in
            view.onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { ids in
                let visible = Set(ids).subtracting([TranscriptAnchor.bottom])
                guard visible != visibility.visibleRowIDs else { return }
                visibleRowsChanged(rows.filter { visible.contains($0.id) })
                updateRunway(rows)
            }
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .modifier(TranscriptSizeChangeAnchor(follow: follow))
        .defaultScrollAnchor(.bottom, for: .alignment)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .transcriptPerfFeature("geometryProjections") { view in
            view
                .onScrollGeometryChange(for: TranscriptViewportHeight.self, of: {
                    TranscriptViewportHeight(container: $0.containerSize.height,
                        unobstructed: $0.containerSize.height - $0.contentInsets.top - $0.contentInsets.bottom,
                        width: $0.containerSize.width)
                }) { _, height in
                    if visibleHeight != height.container { visibleHeight = height.container }
                    htmlVisualSource?.preparation.transcriptFit.observe(height: height.unobstructed, width: height.width)
                }
                .onScrollGeometryChange(for: Bool.self, of: { geometry in
                    geometry.visibleRect.minY < geometry.containerSize.height * 2
                }) { _, nearTop in
                    isNearTop = nearTop
                    updateRunway(rows)
                }
                .onScrollGeometryChange(for: TranscriptViewportState.self, of: { geometry in
                    TranscriptViewportState(viewport: geometry.viewport,
                                            readingBottom: geometry.visibleRect.maxY - geometry.contentInsets.bottom,
                                            readingHeight: geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom)
                }) { _, state in
                    visibility.updateViewport(state.viewport)
                    visibility.setReadingEdge(bottom: state.readingBottom, height: state.readingHeight)
                }
                .onScrollGeometryChange(for: Bool.self, of: { $0.distanceToBottom <= 1 }) { _, atBottom in
                    position.measuredBottom(atBottom, reduceMotion: reduceMotion, hasNewer: items.endsAtNewerHistoryEdge)
                }
        }
        .scrollDismissesKeyboard(.interactively)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { onBackgroundTap() }, including: .all)
        .onAppear {
            visibility.attachReadingPosition(readingPosition, scope: readingScope, follow: follow)
        }
        .onChange(of: ObjectIdentifier(readingPosition)) {
            historyRead = nil
            visibility.attachReadingPosition(readingPosition, scope: readingScope, follow: follow)
            onFirstContent()
            demandNearVisuals()
        }
        .onDisappear {
            animatedScrollEnd?.cancel()
            visibility.detachReadingPosition()
            visibility.setScrollPhase(.idle)
        }
        .onScrollPhaseChange { _, phase, context in
            if phase == .idle, follow.isUserScrolling, let isFar = visibility.isFarFromLatest(in: context.geometry) {
                visibility.setFarFromLatest(isFar)
            }
            phaseChanged(phase, atBottom: context.geometry.distanceToBottom <= 1)
        }
        #endif
    }

    #if os(macOS)
    private func nativeRow(_ row: TranscriptRow) -> some View {
        PerfBuild.count("transcriptRowBody")
        let content = rowView(row)
        return TranscriptRowLayout { content }
            .environment(\.transcriptRowVisibility, TranscriptRowVisibility(rowID: row.id, visibility: visibility))
            #if RC_PERF_HARNESS
            .accessibilityHidden(PerfBuild.isDisabled("accessibility"))
            #endif
    }
    #endif

    #if os(macOS)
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
            demandNearVisuals()
        case .phase(let phase, let atBottom):
            phaseChanged(phase, atBottom: atBottom)
        case .userMoved(let atBottom):
            follow.userScrollMoved(atBottom: atBottom)
        case .userCancelled:
            follow.cancelUserScroll()
        }
    }
    #endif

    private func phaseChanged(_ phase: ScrollPhase, atBottom: Bool) {
        PerfBuild.count("phase.\(phase)")
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-html-visual-fixture") {
            AppLogger(category: "HTMLVisual").notice("html visual fixture scroll phase=\(String(describing: phase)) uptime=\(ProcessInfo.processInfo.systemUptime)")
            #if os(iOS)
            AppPerformanceDiagnostics.pointsOfInterest.emitEvent("HTMLVisualFixtureScroll",
                "phase=\(String(describing: phase), privacy: .public) uptime=\(ProcessInfo.processInfo.systemUptime, privacy: .public) lowPower=\(energyPolicy.isLowPowerModeEnabled, privacy: .public) thermal=\(energyPolicy.thermalState.rawValue, privacy: .public)")
            #else
            AppPerformanceDiagnostics.pointsOfInterest.emitEvent("HTMLVisualFixtureScroll",
                "phase=\(String(describing: phase), privacy: .public) uptime=\(ProcessInfo.processInfo.systemUptime, privacy: .public)")
            #endif
        }
        #endif
        #if os(iOS)
        position.changed(to: phase, atBottom: atBottom, items: items, reduceMotion: reduceMotion)
        htmlVisualSource?.preparation.setInteracting(phase != .idle)
        animatedScrollEnd?.cancel()
        animatedScrollEnd = phase == .animating ? Task { [position] in
            try? await Task.sleep(for: TranscriptPosition.animationSettle)
            guard !Task.isCancelled else { return }
            phaseChanged(.idle, atBottom: position.isAtBottom)
        } : nil
        if phase == .interacting { historyRead = nil }
        if phase == .idle {
            if var read = historyRead, read.target == nil, let target = position.restingTarget {
                read.target = target
                historyRead = read
            }
            trimHistory()
            visibility.captureReadingPosition()
        }
        #else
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
        #endif
    }

    #if os(iOS)
    private func transcriptRows(_ rows: [TranscriptRow]) -> some View {
        let latestRowID = rows.last?.id
        return TranscriptLayout {
            ForEach(rows) { row in
                TranscriptRowContent(inputs: rowInputs(row), presentations: rowPresentations) { mountedRow(row) }
                    .equatable()
                    .background {
                        if row.id == latestRowID {
                            TranscriptLatestEdge(rowID: row.id, visibility: visibility, onGrowth: tailGrew)
                        }
                    }
                    .transition(.opacity)
                    .environment(\.transcriptRowVisibility, TranscriptRowVisibility(rowID: row.id, visibility: visibility))
            }
            // The final clear row is the stable jump-to-bottom target.
            Color.clear
                .frame(height: 20 + bottomBarHeight)
                .id(TranscriptAnchor.bottom)
        }
    }
    #endif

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

    private var expandedTimelineIDs: Set<String> {
        Set(items.compactMap { if case .timeline(let timeline) = $0, timeline.isExpanded { timeline.id } else { nil } })
    }

    private func mountedStart(of rows: [TranscriptRow]) -> Int {
        guard position.reveal != .opening else {
            return TranscriptRow.openingStart(of: rows, isRendered: renderedMessages.isRendered)
        }
        return position.revealedStart(in: rows) ?? 0
    }

    private func mountedRows(from start: Int, of rows: [TranscriptRow]) -> [TranscriptRow] {
        guard start > 0, case .complete = position.reveal else { return Array(rows[start...]) }
        return [.content(.historyEdge(HistoryEdge(kind: .older, cursor: nil)))] + rows[start...]
    }

    private var needsEarlierRows: Bool {
        isRunwayShort || (position.batchFloorRowID != nil && !follow.isFollowingLatest)
    }

    private func revealEarlierRows() async {
        let delay: Duration
        switch position.reveal {
        case .opening:
            let rows = rowProjection.currentRows
            let start = mountedStart(of: rows)
            position.open(at: start, in: rows)
            return
        case .opened:
            delay = .milliseconds(350)
        case .revealing, .complete:
            delay = .milliseconds(16)
        }
        guard needsEarlierRows, position.canPrepareHistory else { return }
        do { try await Task.sleep(for: delay) } catch { return }
        var htmlWaited = false
        while !Task.isCancelled {
            guard position.canPrepareHistory else { return }
            let rows = rowProjection.currentRows
            let end = mountedStart(of: rows)
            let floor = max(batchFloor(before: end, in: rows), follow.isFollowingLatest ? TranscriptRow.followingStart(of: rows) : 0)
            guard floor < end, position.batchFloorRowID != nil || batchIsReady(before: end, in: rows) else {
                position.finishBatch()
                return
            }
            let batch = rows[floor..<end].compactMap(\.message)
            if renderedMessages.hasRendered(batch) {
                guard needsEarlierRows, position.canPrepareHistory else { return }
                let start = max(TranscriptRow.sliceStart(before: end, in: rows), floor)
                if let html = htmlVisualSource, !htmlWaited {
                    let slice = renderedMessages.htmlVisualReferences(in: rows[start..<end].reversed())
                    html.preparation.warm(renderedMessages.htmlVisualReferences(in: rows[floor..<end].reversed()), documents: html.documents)
                    if await html.preparation.awaitMeasured(slice, documents: html.documents,
                                                            atMost: TranscriptReadingRestoration.renderReadinessTimeout) {
                        htmlWaited = true
                        continue
                    }
                }
                switch await position.insertHistory(from: start, floor: floor, in: rows) {
                case .finished: return
                case .replan: continue
                }
            }
            await renderedMessages.prepareMounting(batch)
        }
    }

    private func batchFloor(before end: Int, in rows: [TranscriptRow]) -> Int {
        if let batchFloorRowID = position.batchFloorRowID, let floor = rows.lastIndex(where: { $0.id == batchFloorRowID }), floor < end { return floor }
        return TranscriptRow.batchStart(before: end, in: rows)
    }

    private var isLoadingOlder: Bool {
        historyRead?.edge.kind == .older || historyEdgeStatus[.older] == .loading
    }

    private func batchIsReady(before end: Int, in rows: [TranscriptRow]) -> Bool {
        !isLoadingOlder || !TranscriptRow.backlogIsShort(before: end, in: rows) || (isNearTop && !follow.isFollowingLatest)
    }

    private func updateRunway(_ rows: [TranscriptRow]) {
        let span = PerfBuild.span("chat.runway"); defer { span.end() }
        PerfBuild.count("updateRunway")
        let isShort = isNearTop || TranscriptRow.runwayIsShort(above: visibility.visibleRowIDs, in: rows) == true
        if isRunwayShort != isShort { isRunwayShort = isShort }
    }

    private func visibleRowsChanged(_ visibleRows: [TranscriptRow]) {
        let span = PerfBuild.span("chat.visibility"); defer { span.end() }
        PerfBuild.count("visibleRowsChanged")
        let appeared = visibleRows.filter { !visibility.visibleRowIDs.contains($0.id) }
        position.didShow(Set(visibleRows.map(\.id)))
        if animatesDecorations, !PerfBuild.isDisabled("reveal"), appeared.contains(where: { row in
            guard let message = row.message, message.role == .codex else { return false }
            return renderedMessages[message.id]?.isStreaming == true || renderedMessages.hasPendingWordHaptics(for: message.id)
        }) {
            HapticService.shared.prepareStreaming()
        }
        if appeared.contains(where: \.isMessage) { onFirstContent() }
        demandHistory()
        demandNearVisuals()
    }
    #endif

    private func demandNearVisuals() {
        guard let html = htmlVisualSource else { return }
        let rows = rowProjection.currentRows
        guard let first = rows.firstIndex(where: { visibility.visibleRowIDs.contains($0.id) }),
              let last = rows.lastIndex(where: { visibility.visibleRowIDs.contains($0.id) }) else { return }
        let outward = (1...TranscriptRow.nearVisualRows).flatMap { [first - $0, last + $0] }.filter { rows.indices.contains($0) }
        let near = (Array(first...last) + outward).map { rows[$0] }
        html.preparation.updateNear(renderedMessages.htmlVisualReferences(in: near), documents: html.documents)
    }

    private func demandHistory() {
        let span = PerfBuild.span("chat.history"); defer { span.end() }
        PerfBuild.count("demandHistory")
        let rows = rowProjection.currentRows
        #if os(iOS)
        guard position.pendingRow == nil else { return }
        let start = mountedStart(of: rows)
        #endif
        for row in rows {
            guard case .content(.historyEdge(let edge)) = row.kind, visibility.visibleRowIDs.contains(row.id) else { continue }
            #if os(iOS)
            if edge.kind == .older, start > 0 { continue }
            #endif
            requestHistory(edge)
        }
        guard !follow.isFollowingLatest, isRunwayShort, canPrefetchOlderHistory,
              case .content(.historyEdge(let edge)) = rows.first?.kind, edge.kind == .older else { return }
        #if os(iOS)
        guard TranscriptRow.backlogIsShort(before: start, in: rows) else { return }
        #endif
        requestHistory(edge)
    }

    private func requestHistory(_ edge: HistoryEdge) {
        guard historyRead == nil, historyEdgeStatus[edge.kind] == nil else { return }
        loadHistory(edge)
    }

    private func settleHistoryRead() {
        guard historyRead != nil else { return }
        #if os(iOS)
        let target = follow.isUserScrolling ? nil : historyRead?.target
        #endif
        historyRead = nil
        #if os(iOS)
        if let target { position.restore(target) }
        #endif
        demandHistory()
        #if os(iOS)
        if let target, historyRead != nil { historyRead?.target = target }
        #endif
    }

    #if os(iOS)
    private func trimHistory() {
        guard historyRead == nil || follow.isFollowingLatest else { return }
        let rows = rowProjection.currentRows
        position.trimHistory(in: rows, start: mountedStart(of: rows))
    }

    private func revealRequestedRow() async {
        guard let request = scrollToRow, request.rowID != TranscriptAnchor.bottom else { return }
        var rows = rowProjection.currentRows
        guard let index = rows.firstIndex(where: { $0.id == request.rowID }),
              index < mountedStart(of: rows) else { return }
        if let html = htmlVisualSource {
            let revealed = renderedMessages.htmlVisualReferences(in: rows[index..<mountedStart(of: rows)])
            if await html.preparation.awaitPresentable(revealed, documents: html.documents,
                                                       atMost: TranscriptReadingRestoration.renderReadinessTimeout) {
                guard !Task.isCancelled, scrollToRow?.token == request.token else { return }
                rows = rowProjection.currentRows
            }
        }
        position.revealRequestedRow(request, in: rows, before: mountedStart(of: rows))
    }
    #endif

    private func loadHistory(_ edge: HistoryEdge) {
        guard historyRead == nil, historyEdgeStatus[edge.kind] != .loading, let task = onLoadHistory(edge.kind) else { return }
        #if os(macOS)
        historyRead = TranscriptHistoryRead(edge: edge, task: task)
        #else
        historyRead = TranscriptHistoryRead(edge: edge, task: task, target: position.restingTarget)
        #endif
    }

    #if os(iOS)
    private func visualPlacements(in rows: [TranscriptRow]) -> [String: VisualRow.Placement] {
        Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            guard case .content(.visual(let visual)) = row.kind else { return nil }
            return (row.id, visual.placement)
        })
    }

    private func preserveReadingAfterFold(from before: [String: VisualRow.Placement],
                                          to after: [String: VisualRow.Placement], in rows: [TranscriptRow]) {
        guard !follow.isFollowingLatest, !follow.isUserScrolling, historyRead == nil,
              let anchor = readingPosition.anchor ?? visibility.readingAnchor(),
              let target = TranscriptReadingTarget(anchor),
              rows.prefix(while: { $0.id != target.rowID }).contains(where: {
                  before[$0.id] == .latest && after[$0.id] == .earlier
              }) else { return }
        position.restore(target)
    }
    #endif

    private func applyRowRequest() {
        guard let request = scrollToRow else { return }
        if request.rowID == TranscriptAnchor.bottom {
            appliedRowRequest = request.token
            scrollToBottom()
            return
        }
        historyRead = nil
        #if os(macOS)
        follow.revealRow()
        native.scrollTo(id: request.rowID, anchor: request.anchor,
                        animated: request.motion == .animated && !reduceMotion) {
            appliedRowRequest = request.token
        }
        #else
        appliedRowRequest = request.token
        position.navigate(request, reduceMotion: reduceMotion)
        #endif
    }

    private func scrollToBottom() {
        historyRead = nil
        #if os(macOS)
        scrollHalt.stop()
        follow.followLatest()
        onShowLatest()
        native.latest(animated: !reduceMotion)
        #else
        position.showLatest(reduceMotion: reduceMotion)
        onShowLatest()
        #endif
    }

    #if os(iOS)
    private func tailGrew() {
        position.tailGrew(showLatest: scrollToBottom, reduceMotion: reduceMotion, hasNewer: items.endsAtNewerHistoryEdge)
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

    #if os(iOS)
    @ViewBuilder
    private func mountedRow(_ row: TranscriptRow) -> some View {
        if row.isReadingTarget {
            rowView(row).transcriptPerfFeature("readingFrames") {
                $0.modifier(TranscriptReadingFrame(rowID: row.id,
                    renderedMessageID: row.message.flatMap { $0.inlineContent == nil ? $0.id : nil },
                    renderedMessages: renderedMessages, visibility: visibility))
            }
        } else {
            rowView(row)
        }
    }
    #endif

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
                follow.readHistory()
                if container == nil { loadHistory(edge) } else { _ = onLoadHistory(edge.kind) }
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
            let toggle = { [read = $historyRead, position, container, onToggleTimeline] in
                read.wrappedValue = nil
                if container == nil { position.showTimeline(item.id) }
                onToggleTimeline(timeline.id)
            }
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
            CompactionDivider(marker: marker, visibility: visibility, refresh: refresh)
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

#if os(iOS)
private struct TranscriptLatestEdge: View {
    let rowID: String
    let visibility: TranscriptVisibility
    let onGrowth: () -> Void

    var body: some View {
        Color.clear
            .transcriptPerfFeature("latestEdge") { view in
                view.onGeometryChange(for: TranscriptTail.self, of: { [rowID] geometry in
                    let frame = geometry.frame(in: .named(TranscriptAnchor.content))
                    return TranscriptTail(rowID: rowID, end: frame.maxY, height: geometry.size.height)
                }) { _, tail in
                    if visibility.updateTail(tail) { onGrowth() }
                }
            }
    }
}

struct TranscriptTail: Equatable {
    let rowID: String
    let end: CGFloat
    let height: CGFloat

    func grew(from previous: Self) -> Bool {
        end > previous.end && (rowID != previous.rowID || height > previous.height)
    }
}

private struct TranscriptViewportState: Equatable {
    let viewport: CGRect
    let readingBottom: CGFloat
    let readingHeight: CGFloat
}

private struct TranscriptViewportHeight: Equatable {
    let container: CGFloat
    let unobstructed: CGFloat
    let width: CGFloat
}
#endif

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

#if os(iOS)
private struct TranscriptDecorationAnimations: ViewModifier {
    let follow: TranscriptFollow
    let latestRowID: String?
    let expandedTimelineIDs: Set<String>
    @Environment(\.appEnergyPolicy) private var energyPolicy
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.surfaceVisibility) private var surfaceVisibility

    func body(content: Content) -> some View {
        let animates = energyPolicy.animatesDecorations(sceneActive: scenePhase == .active,
            visible: surfaceVisibility.isVisible, reduceMotion: reduceMotion)
        content
            .animation(follow.isFollowingLatest && animates ? AppControlMotion.move : nil, value: latestRowID)
            .animation(animates ? AppControlMotion.move : nil, value: expandedTimelineIDs)
    }
}

private struct TranscriptSizeChangeAnchor: ViewModifier {
    let follow: TranscriptFollow

    func body(content: Content) -> some View {
        content.defaultScrollAnchor(follow.isFollowingLatest ? .bottom : .top, for: .sizeChanges)
    }
}

#endif

#if os(iOS)
private struct TranscriptRevealTask: ViewModifier {
    @Environment(DrawerPresentation.self) private var drawer: DrawerPresentation?
    let position: TranscriptPosition
    let isRunwayShort: Bool
    let hasEarlierRows: Bool
    let isLoadingOlder: Bool
    let action: @MainActor () async -> Void

    func body(content: Content) -> some View {
        let reveal = position.reveal
        let paused = reveal != .opening && (!hasEarlierRows || !position.canPrepareHistory || drawer?.isSettledClosed == false)
        let step = TranscriptRevealStep(reveal: reveal, isRunwayShort: isRunwayShort, isPaused: paused,
                                        isLoadingOlder: isLoadingOlder)
        return content.task(id: step) {
            if !paused { await action() }
        }
    }
}
#endif

enum TranscriptAnchor {
    static let bottom = "transcript-bottom"
    static let content = "transcript-content"
}

#if os(iOS)
private extension ScrollGeometry {
    var distanceToBottom: CGFloat {
        contentSize.height - (visibleRect.maxY - contentInsets.bottom)
    }

    var viewport: CGRect {
        CGRect(origin: CGPoint(x: contentOffset.x + contentInsets.leading, y: contentOffset.y + contentInsets.top),
            size: containerSize)
    }
}

private struct TranscriptReadingFrame: ViewModifier {
    let rowID: String
    let renderedMessageID: UUID?
    let renderedMessages: RenderedMessageStore
    let visibility: TranscriptVisibility

    func body(content: Content) -> some View {
        let isRendered = renderedMessageID.map { renderedMessages.hasPresentation(for: $0) } ?? true
        return content
            .onGeometryChange(for: CGRect?.self, of: { geometry in
                isRendered ? geometry.frame(in: .named(TranscriptAnchor.content)) : nil
            }) { _, frame in
                visibility.setFrame(frame, rowID: rowID)
            }
    }
}

#endif

@MainActor
@Observable
final class TranscriptVisibility {
    @ObservationIgnored private let readingCapture = TranscriptReadingCapture()
    @ObservationIgnored private var rowStates: [String: TranscriptRowVisibilityState] = [:]
    @ObservationIgnored private(set) var visibleRowIDs: Set<String> = []
    private(set) var isFarFromLatest = false
    @ObservationIgnored private var scrollPhase = ScrollPhase.idle
    @ObservationIgnored fileprivate private(set) var hasScrolled = false
    @ObservationIgnored private var motion: MotionSignpost?
    #if os(iOS)
    @ObservationIgnored private var latestTail: TranscriptTail?
    @ObservationIgnored private var readingEdge: (bottom: CGFloat, height: CGFloat)?

    fileprivate func attachReadingPosition(_ position: TranscriptReadingPosition, scope: UUID, follow: TranscriptFollow) {
        readingCapture.attach(position, scope: scope) {
            follow.isFollowingLatest ? .latest : .reading
        }
    }

    fileprivate func detachReadingPosition() {
        readingCapture.detach()
    }
    func captureReadingPosition() { readingCapture.captureReadingPosition() }
    fileprivate func updateViewport(_ viewport: CGRect) {
        readingCapture.updateViewport(viewport)
    }
    #endif

    fileprivate func rowState(for id: String) -> TranscriptRowVisibilityState {
        if let state = rowStates[id] { return state }
        let state = TranscriptRowVisibilityState()
        state.update(visible: visibleRowIDs.contains(id), phase: scrollPhase)
        rowStates[id] = state
        return state
    }

    func retainRows(_ ids: Set<String>) {
        readingCapture.retainRows(ids)
        for id in rowStates.keys where !ids.contains(id) {
            rowStates.removeValue(forKey: id)?.update(visible: false, phase: scrollPhase)
        }
    }

    func shows(rowID: String) -> Bool { rowState(for: rowID).isVisible }

    fileprivate func setFrame(_ frame: CGRect?, rowID: String) {
        readingCapture.setFrame(frame, rowID: rowID)
    }

    fileprivate func readingAnchor() -> TranscriptReadingAnchor? { readingCapture.readingTarget() }

    func readingTarget() -> TranscriptReadingTarget? {
        readingAnchor().flatMap(TranscriptReadingTarget.init)
    }

    func canTrimReadingPrefix(_ rows: ArraySlice<TranscriptRow>) -> Bool {
        guard let viewports = readingCapture.runwayViewportCount(from: rows.lazy.map(\.id)) else { return false }
        return viewports >= 2.5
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

    #if os(iOS)
    fileprivate func updateTail(_ tail: TranscriptTail) -> Bool {
        let previous = latestTail
        latestTail = tail
        updateFarFromLatest()
        return previous.map { tail.grew(from: $0) } ?? false
    }

    fileprivate func setReadingEdge(bottom: CGFloat, height: CGFloat) {
        readingEdge = (bottom, height)
        updateFarFromLatest()
    }

    private func updateFarFromLatest() {
        guard let latestEnd = latestTail?.end, let readingEdge else { return }
        let isFar = TranscriptLayout.isFarFromLatest(latestEnd: latestEnd, visibleBottom: readingEdge.bottom, viewportHeight: readingEdge.height)
        setFarFromLatest(isFar)
    }

    fileprivate func isFarFromLatest(in geometry: ScrollGeometry) -> Bool? {
        guard let latestEnd = latestTail?.end else { return nil }
        let bottom = geometry.visibleRect.maxY - geometry.contentInsets.bottom
        let height = geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom
        return TranscriptLayout.isFarFromLatest(latestEnd: latestEnd, visibleBottom: bottom, viewportHeight: height)
    }

    #endif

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

#if os(iOS)
private struct TranscriptRowContent<Content: View>: View, Equatable {
    let inputs: TranscriptRowInputs
    let presentationOwner: ObjectIdentifier
    private let presentations: TranscriptRowPresentations
    @State private var presentation: TranscriptRowPresentation
    @ViewBuilder let content: () -> Content

    init(inputs: TranscriptRowInputs, presentations: TranscriptRowPresentations, @ViewBuilder content: @escaping () -> Content) {
        self.inputs = inputs
        self.presentations = presentations
        presentationOwner = ObjectIdentifier(presentations)
        self.content = content
        _presentation = State(initialValue: TranscriptRowPresentation(store: presentations, rowID: inputs.row.id))
    }

    var body: some View {
        let _ = PerfBuild.count("transcriptRowBody")
        let _ = presentation.bind(to: presentations)
        content().modifier(TranscriptSearchHighlight(isHighlighted: inputs.isSearchHighlighted)).environment(\.transcriptRowPresentation, presentation)
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inputs == rhs.inputs && lhs.presentationOwner == rhs.presentationOwner
    }
}
#endif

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

    #if os(iOS)
    private static let openingBudget = 4_000
    private static let sliceTurns = 2
    private static let sliceBudget = 8_000
    private static let batchRowLimit = 80
    private static let followingTurnLimit = HistoryEdgeReader.turnBatch * 3 / 2
    private static let followingBudget = batchBudget * 3 / 2
    private static let followingRowLimit = batchRowLimit * 3 / 2
    #endif
    private static let sliceRowLimit = 16
    static let nearVisualRows = sliceRowLimit
    private static let batchBudget = 160_000
    private static let rowCost = 150

    var mountCost: Int {
        if case .content(.message(let message)) = kind { return Self.rowCost + message.text.utf8.count }
        return Self.rowCost
    }

    #if os(iOS)
    static func openingStart(of rows: [Self], isRendered: (ChatMessage) -> Bool) -> Int {
        var first = start(before: rows.endIndex, in: rows, turns: 1, budget: openingBudget)
        let floor = max(0, rows.count - 8)
        guard first > floor else { return first }
        var remaining = openingBudget
        var includesVisual = false
        for index in (floor..<rows.endIndex).reversed() {
            let row = rows[index]
            remaining -= row.mountCost
            guard remaining >= 0, !row.isHistoryEdge else { break }
            switch row.kind {
            case .content(.visual(let visual)) where visual.placement == .latest:
                guard !includesVisual else { return first }
                includesVisual = true
            case .content(.message(let message)):
                guard message.attachments.isEmpty, isRendered(message) else { return first }
            case .content(.viewedImages), .content(.viewedDocument), .activity:
                return first
            default: break
            }
            first = min(first, index)
        }
        return first
    }

    static func fitsOpening(_ rows: some Sequence<Self>) -> Bool {
        rows.reduce(0) { $0 + $1.mountCost } <= openingBudget
    }

    static func followingStart(of rows: [Self]) -> Int {
        batchStart(before: rows.endIndex, in: rows)
    }

    static func completeStart(firstMessageID: String?, in rows: [Self]) -> Int? {
        guard let firstMessageID else { return 0 }
        guard let first = rows.lastIndex(where: { $0.id == firstMessageID }) else { return nil }
        return rows[..<first].lastIndex(where: \.isMessage).map { $0 + 1 } ?? 0
    }

    static func sliceStart(before end: Int, in rows: [Self]) -> Int {
        max(start(before: end, in: rows, turns: sliceTurns, budget: sliceBudget), end - sliceRowLimit)
    }

    static func batchStart(before end: Int, in rows: [Self]) -> Int {
        max(start(before: end, in: rows, turns: HistoryEdgeReader.turnBatch, budget: batchBudget), end - batchRowLimit)
    }

    static func backlogIsShort(before end: Int, in rows: [Self]) -> Bool {
        !reaches(turns: HistoryEdgeReader.turnBatch, budget: batchBudget, rowLimit: batchRowLimit, rows[..<end])
    }

    static func exceedsFollowingBudget(_ rows: some Collection<Self>) -> Bool {
        reaches(turns: followingTurnLimit, budget: followingBudget, rowLimit: followingRowLimit, rows)
    }

    #endif

    static func runwayIsShort(turns: Int, cost: Int) -> Bool {
        turns < HistoryEdgeReader.turnBatch / 2 && cost < batchBudget / 2
    }

    #if os(iOS)
    static func runwayIsShort(above visibleRowIDs: Set<String>, in rows: [Self]) -> Bool? {
        guard let first = rows.firstIndex(where: { visibleRowIDs.contains($0.id) }) else { return nil }
        var turns = 0
        var cost = 0
        var rowCount = 0
        for row in rows[..<first] {
            rowCount += 1
            turns += row.startsTurn ? 1 : 0
            cost += row.mountCost
            if rowCount >= batchRowLimit / 2 || !runwayIsShort(turns: turns, cost: cost) { return false }
        }
        return true
    }

    private static func reaches(turns: Int, budget: Int, rowLimit: Int, _ rows: some Collection<Self>) -> Bool {
        var cost = 0
        var turnCount = 0
        var rowCount = 0
        for row in rows {
            rowCount += 1
            cost += row.mountCost
            if row.startsTurn { turnCount += 1 }
            if rowCount >= rowLimit || cost >= budget || turnCount >= turns { return true }
        }
        return false
    }

    private static func start(before end: Int, in rows: [Self], turns: Int, budget: Int) -> Int {
        var cost = 0
        var turnCount = 0
        for index in rows[..<end].indices.reversed() {
            cost += rows[index].mountCost
            if rows[index].startsTurn { turnCount += 1 }
            if turnCount >= turns || (cost >= budget && rows[index].isMessage) { return index }
        }
        return 0
    }

    #endif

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

#if os(iOS)
private struct TranscriptRevealStep: Hashable {
    let reveal: TranscriptPosition.Reveal
    let isRunwayShort: Bool
    let isPaused: Bool
    let isLoadingOlder: Bool
}
#endif

/// One explicit page action. User scrolling, a new row request, or leaving the
/// transcript cancels its restoration; saved targets retain identity and alignment.
private struct TranscriptHistoryRead: Identifiable {
    let id = UUID()
    let edge: HistoryEdge
    let task: Task<Void, Never>
    #if os(iOS)
    var target: TranscriptReadingTarget?
    #endif
    var isLoaded = false
}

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

struct TranscriptReadingTarget {
    let rowID: String
    let anchor: UnitPoint
    init?(_ reading: TranscriptReadingAnchor) {
        guard let alignment = reading.identityAlignment else { return nil }
        rowID = reading.rowID
        anchor = UnitPoint(x: 0, y: alignment)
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

    @MainActor var isVisible: Bool { state.isVisible }
    @MainActor var isScrolling: Bool { state.isScrolling }
    @MainActor var isMoving: Bool { state.isMoving }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.state === rhs.state }
}

extension EnvironmentValues {
    @Entry var transcriptRowVisibility: TranscriptRowVisibility?
}
