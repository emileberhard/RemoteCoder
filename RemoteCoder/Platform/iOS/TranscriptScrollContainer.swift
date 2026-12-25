import SwiftUI
import UIKit

struct TranscriptScrollEvents {
    var needsHistory: (HistoryEdge.Kind) -> Void = { _ in }
    var visibleRowsChanged: (_ visible: Set<String>, _ appeared: [TranscriptRow]) -> Void = { _, _ in }
    var phaseChanged: (ScrollPhase) -> Void = { _ in }
    var viewportChanged: (CGSize) -> Void = { _ in }
    var followedGrowth: () -> Void = {}
}

@MainActor
final class TranscriptScrollContainer: UIScrollView {
    private enum Destination {
        case latest
        case row(String, UnitPoint?)
    }

    private struct AwaitedRow {
        let id: String
        let anchor: UnitPoint?
    }

    private enum Reach {
        static let ahead: CGFloat = 2.5
        static let behind: CGFloat = 1
        static let retained: CGFloat = 1
        static let rendered: CGFloat = 6
        static let loaded: CGFloat = 10
        static let loadedConservingEnergy: CGFloat = 4
        static let loadedSeconds: CGFloat = 3
        static let keptBehind: CGFloat = 5
        static let hostLimit = 96
        static let visibleBudget: CFTimeInterval = 0.008
        static let movingBudget: CFTimeInterval = 0.004
        static let restingBudget: CFTimeInterval = 0.006
    }

    let visibility = TranscriptVisibility()
    let follow = TranscriptFollow(isFollowingLatest: true)
    let rowProjection = TranscriptRowProjection()
    var events = TranscriptScrollEvents()
    var hasHistoryRoom = true {
        didSet { if hasHistoryRoom != oldValue { setNeedsLayout() } }
    }
    var preparesAhead = true {
        didSet { if preparesAhead != oldValue { setNeedsLayout() } }
    }

    private let rowsView = TranscriptRowsView()
    private var order: [TranscriptLogicalRow] = []
    private var rows: [String: TranscriptLogicalRow] = [:]
    private var hosts: [String: TranscriptRowHost] = [:]
    private(set) var index: TranscriptRowIndex?
    private var pinnedRows: Set<String> = []
    private weak var editedView: UIView?
    private var editedRow: String?
    private var staleHosts: Set<String> = []
    private var environment: EnvironmentValues?
    private var environmentInputs: TranscriptHostEnvironment?
    private var presentationOwner: ObjectIdentifier?
    private var renderedMessages: RenderedMessageStore?
    private var rowContent: ((TranscriptRowInputs) -> AnyView)?
    private var preparation: Task<Void, Never>?
    private var reservedBottom: CGFloat = 0
    private var insets = UIEdgeInsets.zero
    private var columnWidth: CGFloat = 0
    private var laidOutSize = CGSize.zero
    private var needsRebuild = false
    private var measurements: [String: CGFloat] = [:]
    private var geometryIsStale: Bool { needsRebuild || !measurements.isEmpty }
    private var needsPlacement = false
    private var reflows = false
    private var joinsOlderPage = false
    private var motion: Animation?
    private var destination: Destination?
    private var awaitedRow: AwaitedRow?
    private var phase = ScrollPhase.idle
    private var isUnsettled = false
    private var travel: CGFloat = 0
    private var lastSample: (offset: CGFloat, time: CFTimeInterval)?
    private var speed: CGFloat = 0
    private var frameSpent: CFTimeInterval = 0
    private var hasPendingRows = false
    private var reportedViewport = CGSize.zero
    private weak var readingPosition: TranscriptReadingPosition?
    weak var crossfade: TranscriptCrossfade?
    private lazy var frames = UIUpdateLink(view: self) { [weak self] _, _ in self?.beginFrame() }

    init() {
        super.init(frame: .zero)
        delegate = self
        contentInsetAdjustmentBehavior = .never
        automaticallyAdjustsScrollIndicatorInsets = false
        alwaysBounceVertical = true
        showsHorizontalScrollIndicator = false
        keyboardDismissMode = .interactive
        backgroundColor = .clear
        topEdgeEffect.style = .soft
        bottomEdgeEffect.style = .soft
        addSubview(rowsView)
        for name in [UITextField.textDidBeginEditingNotification, UITextView.textDidBeginEditingNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(editingBegan), name: name, object: nil)
        }
        for name in [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(editingEnded), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { nil }

    var mountedRowIDs: Set<String> { Set(hosts.keys) }
    var restsAtLatest: Bool { isAtRest && destination == nil && isAtBottom && follow.isFollowingLatest }
    private var isMovingByHand: Bool { isTracking || isDragging || isDecelerating }
    private var isAtRest: Bool { phase == .idle && !isMovingByHand }
    private var minimumOffset: CGFloat { -contentInset.top }
    private var maximumOffset: CGFloat { max(minimumOffset, contentSize.height + contentInset.bottom - bounds.height) }
    private var isAtBottom: Bool { maximumOffset - contentOffset.y <= 1 }
    private var readingViewport: CGRect { bounds.inset(by: insets) }

    func setRows(_ inputs: [TranscriptRowInputs], presentations: TranscriptRowPresentations,
                 renderedMessages: RenderedMessageStore, reservedBottom: CGFloat, animatesChanges: Bool,
                 environment: EnvironmentValues, environmentInputs: TranscriptHostEnvironment,
                 content: @escaping (TranscriptRowInputs) -> AnyView) {
        let span = PerfBuild.span("rows.update"); defer { span.end() }
        if let previous = self.environmentInputs, environmentInputs.reflows(comparedTo: previous) { reflows = true }
        let refreshesHosts = self.environmentInputs != environmentInputs || self.renderedMessages !== renderedMessages
            || presentationOwner != ObjectIdentifier(presentations)
        self.environment = environment
        self.environmentInputs = environmentInputs
        self.renderedMessages = renderedMessages
        presentationOwner = ObjectIdentifier(presentations)
        rowContent = content
        let reorders = inputs.count != order.count || zip(inputs, order).contains { $0.row.id != $1.id }
        let estimateWidth = columnWidth > 0 ? columnWidth : 360
        if reorders {
            joinsOlderPage = order.first.map { $0.inputs.row.isHistoryEdge && $0.inputs.row != inputs.first?.row } ?? false
            let ids = Set(inputs.map(\.row.id))
            for row in order where !ids.contains(row.id) { forget(row.id) }
            if animatesChanges, follow.isFollowingLatest, isAtRest, inputs.last?.row.id != order.last?.id, !order.isEmpty {
                motion = AppControlMotion.move
            }
            order = inputs.map { input in
                if let row = rows[input.row.id] { return row }
                let row = logicalRow(input, presentations: presentations, width: estimateWidth, environment: environmentInputs)
                rows[row.id] = row
                return row
            }
            visibility.retainRows(ids)
        }
        for (row, input) in zip(order, inputs) {
            let id = row.id
            row.presentation.bind(to: presentations)
            guard refreshesHosts || row.inputs != input else { continue }
            if animatesChanges, changesFold(from: row.inputs.row, to: input.row) { motion = AppControlMotion.move }
            if hosts[id] == nil { row.update(input, width: estimateWidth, environment: environmentInputs) } else { row.inputs = input }
            staleHosts.insert(id)
        }
        guard reorders || !staleHosts.isEmpty || self.reservedBottom != reservedBottom else { return }
        self.reservedBottom = reservedBottom
        needsRebuild = true
        setNeedsLayout()
    }

    func setInsets(_ next: UIEdgeInsets, animation: Animation?) {
        guard insets != next else { return }
        insets = next
        verticalScrollIndicatorInsets = next
        guard index != nil else { return }
        let adjust = { [self] in
            applyRange()
            guard isAtRest else { return }
            contentOffset.y = follow.isFollowingLatest ? maximumOffset : min(contentOffset.y, maximumOffset)
            keepEditedTextVisible()
        }
        if let animation { UIView.animate(animation, changes: adjust) } else { adjust() }
        setNeedsLayout()
    }

    private func keepEditedTextVisible() {
        guard let editedView, isAtRest else { return }
        let hidden = editedView.convert(editedView.bounds, to: self).maxY + TranscriptLayout.spacing - readingViewport.maxY
        if hidden > 0 { contentOffset.y = min(maximumOffset, contentOffset.y + hidden) }
    }

    func attach(_ position: TranscriptReadingPosition, scope: UUID) {
        readingPosition = position
        position.attach(self, scope: scope)
    }

    func beginVisit() {
        halt()
        awaitedRow = nil
        follow.followLatest()
        needsRebuild = true
        setNeedsLayout()
    }

    func retire() {
        preparation?.cancel()
        for row in order { forget(row.id) }
        order.removeAll()
        events = TranscriptScrollEvents()
        environment = nil
        rowContent = nil
    }

    private func halt() {
        stopScrollingAndZooming()
        destination = nil
        change(to: .idle)
    }

    func showLatest(animated: Bool) {
        halt()
        awaitedRow = nil
        follow.followLatest()
        let start = contentOffset.y
        layoutIfNeeded()
        contentOffset.y = maximumOffset
        layoutIfNeeded()
        contentOffset.y = maximumOffset
        if animated { animateArrival(at: .latest, from: start) }
    }

    func reveal(_ rowID: String, anchor: UnitPoint?, animated: Bool) {
        halt()
        awaitedRow = AwaitedRow(id: rowID, anchor: anchor)
        let start = contentOffset.y
        setNeedsLayout()
        layoutIfNeeded()
        if animated, awaitedRow == nil { animateArrival(at: .row(rowID, anchor), from: start) }
    }

    private func animateArrival(at destination: Destination, from start: CGFloat) {
        let end = contentOffset.y
        guard window != nil, abs(end - start) > 1 else { return }
        contentOffset.y = end + max(-bounds.height / 2, min(bounds.height / 2, start - end))
        self.destination = destination
        change(to: .animating)
        layoutIfNeeded()
        setContentOffset(CGPoint(x: 0, y: end), animated: true)
    }

    func shows(_ frameInWindow: CGRect) -> Bool { convert(readingViewport, to: nil).intersects(frameInWindow) }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window == nil else {
            crossfade?.arrive(rowsView)
            setNeedsLayout()
            return
        }
        halt()
        needsRebuild = true
        frames.isEnabled = false
        preparation?.cancel()
        preparation = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard window != nil, bounds.width > 0, bounds.height > 0, rowContent != nil else { return }
        let span = PerfBuild.span("rows.layout"); defer { span.end() }
        sampleTravel()
        adoptWidth()
        refreshStaleHosts()
        if geometryIsStale {
            commitGeometry()
        } else if isUnsettled, isAtRest {
            settle(afterGrowth: false)
        }
        fillViewport()
        approachAwaitedRow()
        prepareAhead()
        placeHosts(motion)
        motion = nil
        publish()
    }

    private func logicalRow(_ input: TranscriptRowInputs, presentations: TranscriptRowPresentations, width: CGFloat,
                            environment: TranscriptHostEnvironment) -> TranscriptLogicalRow {
        let id = input.row.id
        let row = TranscriptLogicalRow(inputs: input, presentations: presentations, width: width, scale: environment.interfaceScale,
                                       htmlVisualTheme: environment.htmlVisualTheme, htmlVisualSource: environment.htmlVisualSource)
        row.presentation.onPinChange = { [weak self] pinned in
            guard let self else { return }
            if pinned { pinnedRows.insert(id) } else { pinnedRows.remove(id) }
            setNeedsLayout()
        }
        return row
    }

    private func forget(_ id: String) {
        rows.removeValue(forKey: id)?.presentation.onPinChange = { _ in }
        pinnedRows.remove(id)
        removeHost(id)
    }

    private func removeHost(_ id: String) {
        hosts.removeValue(forKey: id)?.remove()
        staleHosts.remove(id)
    }

    private func changesFold(from previous: TranscriptRow, to next: TranscriptRow) -> Bool {
        guard case .content(.timeline(let old)) = previous.kind, case .content(.timeline(let new)) = next.kind else { return false }
        return old.isExpanded != new.isExpanded
    }

    private func adoptWidth() {
        let scale = environmentInputs?.interfaceScale ?? 1
        let width = max(1, min(bounds.width - TranscriptColumn.horizontalMargin * 2, ReadableContentWidth.transcript * scale))
        if bounds.size != laidOutSize {
            laidOutSize = bounds.size
            needsRebuild = true
        }
        guard width != columnWidth else { return }
        if columnWidth > 0 { reflows = true }
        columnWidth = width
        for (id, host) in hosts { rows[id]?.height = host.measure(width: width) }
        needsRebuild = true
    }

    private func refreshStaleHosts() {
        guard !staleHosts.isEmpty else { return }
        for id in staleHosts {
            guard let host = hosts[id], let row = rows[id] else { continue }
            host.show(content(of: row))
            row.height = host.measure(width: columnWidth)
        }
        staleHosts.removeAll(keepingCapacity: true)
        needsRebuild = true
    }

    private func content(of row: TranscriptLogicalRow) -> some View {
        PerfBuild.count("transcriptRowBody")
        return rowContent?(row.inputs)
            .modifier(TranscriptSearchHighlight(isHighlighted: row.inputs.isSearchHighlighted))
            .environment(\.transcriptRowPresentation, row.presentation)
            .environment(\.transcriptRowVisibility, TranscriptRowVisibility(rowID: row.inputs.row.id, visibility: visibility))
            .environment(\.self, environment ?? EnvironmentValues())
    }

    private func mount(_ id: String) {
        guard let row = rows[id], hosts[id] == nil else { return }
        let started = CACurrentMediaTime()
        let span = PerfBuild.span("rows.mount"); defer { span.end() }
        let host = TranscriptRowHost(in: rowsView, parent: owner)
        hosts[id] = host
        host.show(content(of: row))
        let height = host.measure(width: columnWidth)
        host.onHeightChange = { [weak self] height in self?.rowGrew(id, to: height) }
        let spent = CACurrentMediaTime() - started
        frameSpent += spent
        #if RC_PERF_HARNESS
        if spent > 0.01 {
            let message = row.inputs.row.message
            let blocks = message.flatMap { renderedMessages?[$0.id]?.blocks } ?? []
            slowMountsForBench.append("\(Int(spent * 1000)) ms \(Int(height)) pt \(message?.role.rawValue ?? "other") \(blocks.count) blocks")
        }
        #endif
        needsPlacement = true
        guard row.height != height else { return }
        row.height = height
        measurements[id] = height
    }

    private var owner: UIViewController? {
        sequence(first: self as UIResponder, next: \.next).first { $0 is UIViewController } as? UIViewController
    }

    private func rowGrew(_ id: String, to height: CGFloat) {
        guard let row = rows[id], row.height != height else { return }
        let isStreaming = row.inputs.row.message.map { renderedMessages?[$0.id]?.isStreaming == true } ?? false
        if !isStreaming, isAtRest, environmentInputs?.reduceMotion == false, hosts[id]?.isPlaced == true { motion = AppControlMotion.move }
        row.height = height
        measurements[id] = height
        setNeedsLayout()
    }

    private func isEdge(_ id: String) -> Bool { rows[id]?.inputs.row.isHistoryEdge == true }

    private func edge(_ row: TranscriptLogicalRow?) -> HistoryEdge.Kind? {
        guard case .content(.historyEdge(let edge)) = row?.inputs.row.kind else { return nil }
        return edge.kind
    }

    private func isReady(_ id: String) -> Bool {
        guard let message = rows[id]?.inputs.row.message else { return true }
        return renderedMessages?.isReady(message) == true
    }

    private var hasOlderEdge: Bool { edge(order.first) == .older }
    private var endsAtNewerEdge: Bool { edge(order.last) == .newer }

    private func stillRow() -> TranscriptRowIndex.Row? {
        guard let index else { return nil }
        func survives(_ row: TranscriptRowIndex.Row) -> Bool { rows[row.id] != nil && !isEdge(row.id) }
        if case .row(let id, _) = destination, let row = index.row(for: id), survives(row) { return row }
        let visible = index.rows(in: bounds)
        let placed = visible.filter { hosts[$0.id]?.isPlaced == true && survives($0) }
        if joinsOlderPage, let row = topOfUnbrokenRun(placed) { return row }
        if let row = placed.first(where: { $0.maxY > readingViewport.minY }) ?? placed.first { return row }
        if travel < 0, let row = index.row(after: bounds.maxY), survives(row) { return row }
        return visible.first(where: survives)
    }

    private func topOfUnbrokenRun(_ visible: [TranscriptRowIndex.Row]) -> TranscriptRowIndex.Row? {
        guard var top = visible.last, var position = order.lastIndex(where: { $0.id == top.id }) else { return nil }
        for row in visible.dropLast().reversed() {
            guard position > 0, order[position - 1].id == row.id else { break }
            position -= 1
            top = row
        }
        return top
    }

    private func commitGeometry() {
        let span = PerfBuild.span("rows.geometry"); defer { span.end() }
        let still = stillRow()
        joinsOlderPage = false
        let scale = traitCollection.displayScale
        let lastHeight = index.map { previous in
            order.last.flatMap { previous.row(for: $0.id)?.height } ?? 0
        }
        if needsRebuild || index?.resize(measurements, keeping: still?.id, scale: scale) != true {
            index = rebuiltIndex(keeping: still, scale: scale)
        }
        needsRebuild = false
        reflows = false
        measurements.removeAll(keepingCapacity: true)
        guard let last = index?.last else { return }
        needsPlacement = true
        applyRange()
        settle(afterGrowth: lastHeight.map { last.height > $0 } ?? false)
    }

    private func rebuiltIndex(keeping still: TranscriptRowIndex.Row?, scale: CGFloat) -> TranscriptRowIndex? {
        let heights = order.map { ($0.height * scale).rounded(.up) / scale }
        var top = index?.first?.minY ?? 0
        var above: CGFloat = 0
        for (position, row) in order.enumerated() {
            if let still {
                if row.id == still.id {
                    let read = reflows ? max(0, min(1, (readingViewport.minY - still.minY) / max(1, still.height))) : 0
                    top = still.minY - above - read * (heights[position] - still.height)
                    break
                }
            } else if !row.inputs.row.isHistoryEdge, let previous = index?.row(for: row.id) {
                top = previous.minY - above
                break
            }
            above += heights[position] + TranscriptLayout.spacing
        }
        var placements: [TranscriptRowIndex.Row] = []
        placements.reserveCapacity(order.count)
        var y = top
        for (position, logical) in order.enumerated() {
            let row = logical.inputs.row
            placements.append(.init(id: row.id, role: row.isReadingTarget ? .reading : .content, startsTurn: row.startsTurn,
                                    mountCost: row.mountCost, minY: y, height: heights[position]))
            y += heights[position] + TranscriptLayout.spacing
        }
        guard !placements.isEmpty else { return nil }
        return TranscriptRowIndex(rows: placements, bounds: CGRect(x: 0, y: top, width: bounds.width, height: y - top),
                                  following: index)
    }

    private func applyRange() {
        guard let first = index?.first, let last = index?.last else { return }
        let end = last.maxY + TranscriptLayout.spacing + 20 + reservedBottom
        let open = hasOlderEdge ? bounds.height : 0
        let shortTop = bounds.height - end - insets.bottom
        let inset = UIEdgeInsets(top: max(insets.top + 12 - first.minY + open, shortTop), left: 0, bottom: insets.bottom + min(0, end), right: 0)
        let size = CGSize(width: bounds.width, height: max(0, end))
        let offset = contentOffset
        if contentSize != size { contentSize = size }
        if contentInset != inset { contentInset = inset }
        if contentOffset != offset { contentOffset = offset }
    }

    private func settle(afterGrowth grew: Bool) {
        isUnsettled = !isAtRest
        guard destination == nil, isAtRest else { return }
        if grew, follow.waitsForGrowth {
            events.followedGrowth()
            return
        }
        let target = follow.isFollowingLatest ? maximumOffset : min(maximumOffset, max(minimumOffset, contentOffset.y))
        guard abs(target - contentOffset.y) > 0.01 else { return }
        if let motion { UIView.animate(motion) { self.contentOffset.y = target } } else { contentOffset.y = target }
    }

    private func approachAwaitedRow() {
        guard let row = awaitedRow, isAtRest, index?.row(for: row.id) != nil else { return }
        follow.revealRow()
        for _ in 0..<4 {
            guard let target = offset(of: .row(row.id, row.anchor)) else { return }
            if hosts[row.id] != nil { awaitedRow = nil }
            guard abs(target - contentOffset.y) > 0.5 else { return }
            contentOffset.y = target
            fillViewport()
        }
    }

    private func fillViewport() {
        hasPendingRows = false
        for _ in 0..<16 {
            guard let visible = index?.rows(in: bounds).map(\.id) else { return }
            let missing = visible.filter { hosts[$0] == nil && isReady($0) }
            guard !missing.isEmpty else { return }
            for id in follow.isFollowingLatest || travel < 0 ? missing.reversed() : missing {
                guard isAtRest || frameSpent < Reach.visibleBudget else {
                    hasPendingRows = true
                    break
                }
                mount(id)
            }
            if geometryIsStale { commitGeometry() }
            if hasPendingRows { return }
        }
    }

    private func prepareAhead() {
        if let index { mountAhead(in: index) } else { return }
        if geometryIsStale { commitGeometry() }
        frames.isEnabled = hasPendingRows || !isAtRest
        frames.requiresContinuousUpdates = hasPendingRows || isUnsettled || phase == .animating
        let height = bounds.height
        prepareRenders(CGRect(x: 0, y: bounds.minY - height * Reach.rendered, width: bounds.width, height: height * (Reach.rendered + 2)))
    }

    private func mountAhead(in index: TranscriptRowIndex) {
        let height = bounds.height
        let movesDown = travel > 0 && !isAtRest
        let above = height * (movesDown ? Reach.behind : Reach.ahead)
        let below = follow.isFollowingLatest ? 0 : height * (movesDown ? Reach.ahead : Reach.behind)
        let wanted = CGRect(x: 0, y: bounds.minY - above, width: bounds.width, height: above + height + below)
        let retained = wanted.insetBy(dx: 0, dy: -height * Reach.retained)
        let kept = Set(index.rows(in: retained).map(\.id)).union(pinnedRows).union(editedRow.map { [$0] } ?? [])
        for id in Array(hosts.keys) where !kept.contains(id) { removeHost(id) }
        let missing = preparesAhead ? index.rows(in: wanted).filter { hosts[$0.id] == nil && isReady($0.id) } : []
        let budget = isAtRest ? Reach.restingBudget : Reach.movingBudget
        for row in nearestFirst(missing) {
            guard frameSpent < budget, hosts.count < Reach.hostLimit else {
                hasPendingRows = hosts.count < Reach.hostLimit
                break
            }
            mount(row.id)
        }
    }

    private func distance(to row: TranscriptRowIndex.Row) -> CGFloat {
        max(0, bounds.minY - row.maxY, row.minY - bounds.maxY)
    }

    private func nearestFirst(_ rows: [TranscriptRowIndex.Row]) -> [TranscriptRowIndex.Row] {
        rows.sorted { distance(to: $0) < distance(to: $1) }
    }

    private func prepareRenders(_ region: CGRect) {
        guard preparation == nil, let index, let renderedMessages else { return }
        let missing = index.rows(in: region).filter { !isReady($0.id) }
        guard !missing.isEmpty else { return }
        let messages = nearestFirst(missing).prefix(32).compactMap { rows[$0.id]?.inputs.row.message }
        preparation = Task { [weak self] in
            await renderedMessages.prepareMounting(messages)
            guard let self, !Task.isCancelled else { return }
            preparation = nil
            setNeedsLayout()
        }
    }

    private func placeHosts(_ motion: Animation?) {
        guard let index else { return }
        let edge = hasOlderEdge ? index.first : nil
        let x = ((bounds.width - columnWidth) / 2 * traitCollection.displayScale).rounded() / traitCollection.displayScale
        func frame(for row: TranscriptRowIndex.Row) -> CGRect {
            let y = row.id == edge?.id ? min(row.minY, bounds.midY) : row.minY
            return CGRect(x: x, y: y, width: columnWidth, height: row.height)
        }
        guard needsPlacement else {
            if let edge, let host = hosts[edge.id] {
                UIView.performWithoutAnimation { host.place(in: frame(for: edge)) }
            }
            return
        }
        needsPlacement = false
        var arriving: [(TranscriptRowHost, CGRect)] = []
        var moving: [(TranscriptRowHost, CGRect)] = []
        for (id, host) in hosts {
            guard let row = index.row(for: id) else { continue }
            let placement = (host, frame(for: row))
            if host.isPlaced { moving.append(placement) } else { arriving.append(placement) }
        }
        UIView.performWithoutAnimation { for (host, frame) in arriving { host.place(in: frame) } }
        guard let motion else {
            UIView.performWithoutAnimation { for (host, frame) in moving { host.place(in: frame) } }
            return
        }
        for (host, _) in arriving { host.view.alpha = 0 }
        UIView.animate(motion) {
            for (host, frame) in moving { host.place(in: frame) }
            for (host, _) in arriving { host.view.alpha = 1 }
        }
    }

    private func publish() {
        guard let index else { return }
        let viewport = CGSize(width: bounds.width, height: readingViewport.height)
        if viewport != reportedViewport {
            reportedViewport = viewport
            visibility.setReadingHeight(viewport.height)
            events.viewportChanged(viewport)
        }
        visibility.setFarFromLatest(TranscriptLayout.isFarFromLatest(latestEnd: index.last?.maxY ?? 0, visibleBottom: readingViewport.maxY,
                                                                     viewportHeight: readingViewport.height))
        PerfBuild.gauge("transcriptSubviews", hosts.count)
        let visible = index.visibility(in: readingViewport).ids.filter { hosts[$0]?.isPlaced == true }
        if visible != visibility.visibleRowIDs {
            let appeared = visible.subtracting(visibility.visibleRowIDs).compactMap { rows[$0]?.inputs.row }
            visibility.setVisibleRowIDs(visible)
            events.visibleRowsChanged(visible, appeared)
        }
        demandHistory()
    }

    private func demandHistory() {
        guard let first = index?.first, let last = index?.last else { return }
        let screens = environment?.appEnergyPolicy.conservesEnergy == true ? Reach.loadedConservingEnergy : Reach.loaded
        let reach = max(bounds.height * screens, speed * Reach.loadedSeconds)
        let above = bounds.minY - first.minY
        let below = last.maxY - bounds.maxY
        func isShort(_ runway: CGFloat, opposite: CGFloat, isTowards: Bool) -> Bool {
            guard runway < reach, !hasHistoryRoom else { return runway < reach }
            return isTowards && (runway < bounds.height || (!isAtRest && opposite > bounds.height * Reach.keptBehind))
        }
        if hasOlderEdge, !follow.isFollowingLatest, isShort(above, opposite: below, isTowards: travel <= 0) {
            events.needsHistory(.older)
        }
        if endsAtNewerEdge, isShort(below, opposite: above, isTowards: travel >= 0) { events.needsHistory(.newer) }
        for id in visibility.visibleRowIDs {
            if case .reload(let turnID) = edge(rows[id]) { events.needsHistory(.reload(turnID: turnID)) }
        }
    }

    private func offset(of destination: Destination) -> CGFloat? {
        switch destination {
        case .latest: return maximumOffset
        case .row(let id, let anchor):
            guard let origin = index?.origin(for: id, anchor: anchor, viewport: readingViewport) else { return nil }
            return min(maximumOffset, max(minimumOffset, origin - insets.top))
        }
    }

    private func beginFrame() {
        frameSpent = 0
        if phase == .animating, !isScrollAnimating { return settled() }
        if hasPendingRows || geometryIsStale || (isUnsettled && isAtRest) { setNeedsLayout() }
    }

    private func sampleTravel() {
        let now = CACurrentMediaTime()
        if let last = lastSample, last.offset != contentOffset.y, now > last.time {
            travel = contentOffset.y - last.offset
            if !isAtRest { speed = max(abs(travel) / (now - last.time), speed * 0.9) }
        }
        if isAtRest { speed = 0 }
        lastSample = (contentOffset.y, now)
    }

    private func change(to next: ScrollPhase) {
        guard phase != next else { return }
        phase = next
        visibility.setScrollPhase(next)
        events.phaseChanged(next)
    }

    private func settled() {
        destination = nil
        let away: TranscriptFollowState.Rest = visibility.isFarFromLatest ? .reading : .nearby
        _ = follow.endUserScroll(at: isAtBottom ? .latest : away, endsAtNewerEdge: endsAtNewerEdge)
        change(to: .idle)
        isUnsettled = true
        setNeedsLayout()
    }

    #if RC_PERF_HARNESS
    var slowMountsForBench: [String] = []

    var loadedAboveForBench: CGFloat {
        guard let first = index?.first else { return 0 }
        return bounds.minY + insets.top - (isEdge(first.id) ? first.maxY + TranscriptLayout.spacing : first.minY)
    }

    var blankHeightForBench: CGFloat {
        guard let index else { return bounds.height }
        let unplaced = index.rows(in: readingViewport).filter { hosts[$0.id]?.isPlaced != true }
            .reduce(0) { $0 + min($1.maxY, readingViewport.maxY) - max($1.minY, readingViewport.minY) }
        return unplaced + max(0, -loadedAboveForBench)
    }

    var waitsForRenderForBench: Bool {
        index?.rows(in: readingViewport).contains { hosts[$0.id]?.isPlaced != true && !isReady($0.id) } == true
    }

    struct PlacedRowForBench {
        let minY: CGFloat
        let height: CGFloat
        let kind: String
    }

    var placedRowsForBench: [String: PlacedRowForBench] {
        guard let index else { return [:] }
        return Dictionary(uniqueKeysWithValues: index.rows(in: bounds).filter { hosts[$0.id]?.isPlaced == true && !isEdge($0.id) }.map {
            ($0.id, PlacedRowForBench(minY: $0.minY, height: $0.height, kind: rows[$0.id]?.inputs.row.message?.role.rawValue ?? "other"))
        })
    }
    #endif

    @objc private func editingBegan(_ notification: Notification) {
        guard let view = notification.object as? UIView, view.isDescendant(of: rowsView) else { return }
        editedView = view
        editedRow = hosts.first { view.isDescendant(of: $0.value.view) }?.key
        keepEditedTextVisible()
    }

    @objc private func editingEnded(_ notification: Notification) {
        guard let view = notification.object as? UIView, view.isDescendant(of: rowsView) else { return }
        editedView = nil
        editedRow = nil
        setNeedsLayout()
    }
}

extension TranscriptScrollContainer: TranscriptReadingPositionCapturing {
    func captureReadingPosition() {
        let anchor = follow.isFollowingLatest ? nil
            : index?.preservationAnchor(in: readingViewport, among: mountedRowIDs, layout: nil)
        readingPosition?.record(isFollowingLatest: follow.isFollowingLatest, anchor: anchor)
    }
}

extension TranscriptScrollContainer: UIScrollViewDelegate {
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        destination = nil
        awaitedRow = nil
        follow.beginUserScroll()
        change(to: .interacting)
        follow.userScrollMoved(atBottom: isAtBottom)
        frames.isEnabled = true
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if phase == .idle, isScrollAnimating {
            awaitedRow = nil
            follow.beginUserScroll()
            change(to: .animating)
        }
        if isMovingByHand { follow.userScrollMoved(atBottom: isAtBottom) }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if decelerate { change(to: .decelerating) } else { settled() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settled() }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { settled() }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        guard let first = order.first(where: { !$0.inputs.row.isHistoryEdge }) else { return false }
        reveal(first.id, anchor: .top, animated: true)
        return false
    }
}

private final class TranscriptRowsView: UIView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { true }
}

struct TranscriptPreparation: ViewModifier {
    let container: TranscriptScrollContainer
    @Environment(DrawerPresentation.self) private var drawer: DrawerPresentation?

    func body(content: Content) -> some View {
        content.onChange(of: drawer?.isSettledClosed != false, initial: true) { _, isUncovered in container.preparesAhead = isUncovered }
    }
}

struct TranscriptScrollSurface: UIViewRepresentable {
    let container: TranscriptScrollContainer
    let rows: [TranscriptRowInputs]
    let presentations: TranscriptRowPresentations
    let renderedMessages: RenderedMessageStore
    let reservedBottom: CGFloat
    let hasHistoryRoom: Bool
    let events: TranscriptScrollEvents
    let content: (TranscriptRowInputs) -> AnyView
    @Environment(AppThemeStore.self) private var themeStore

    func makeUIView(context: Context) -> TranscriptScrollContainer {
        container.crossfade = context.environment.transcriptCrossfade
        return container
    }

    func updateUIView(_ container: TranscriptScrollContainer, context: Context) {
        let environment = context.environment
        container.events = events
        container.hasHistoryRoom = hasHistoryRoom
        container.setRows(rows, presentations: presentations, renderedMessages: renderedMessages,
                          reservedBottom: reservedBottom,
                          animatesChanges: !context.transaction.disablesAnimations && environment.appEnergyPolicy.animatesDecorations(sceneActive: environment.scenePhase == .active,
                              visible: environment.surfaceVisibility.isVisible, reduceMotion: environment.accessibilityReduceMotion),
                          environment: environment,
                          environmentInputs: TranscriptHostEnvironment(environment, themeStore: themeStore, codeExportPresenter: nil),
                          content: content)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TranscriptScrollContainer, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
}

extension EnvironmentValues {
    @Entry var transcriptScroll: TranscriptScrollContainer?
}
