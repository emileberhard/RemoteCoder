#if os(iOS)
import SwiftUI

@MainActor
@Observable
final class TranscriptPosition {
    enum Reveal: Hashable {
        case opening
        case opened(String)
        case revealing(String)
        case complete(firstMessageID: String?)
    }

    enum Insertion { case finished, replan }

    private enum Pending {
        case row(String)
        case latest
    }

    static let animationSettle = Duration.milliseconds(1_500)
    let interaction = TranscriptScrollInteraction()
    let visibility = TranscriptVisibility()
    let follow = TranscriptFollow(isFollowingLatest: true)
    let rowProjection = TranscriptRowProjection()
    private(set) var reveal = Reveal.opening
    private(set) var batchFloorRowID: String?
    var isAttached = true
    private var phase = ScrollPhase.idle
    private(set) var requestRevision = 0
    private var pending: Pending?
    @ObservationIgnored private var value = ScrollPosition(id: TranscriptAnchor.bottom, anchor: .bottom)
    @ObservationIgnored private(set) var isAtBottom = true
    @ObservationIgnored private var mountedRowIDs: Set<String> = []

    fileprivate var binding: Binding<ScrollPosition> {
        Binding(get: { self.value }, set: { self.value = $0 })
    }

    var pendingRow: String? {
        if case .row(let id) = pending { return id }
        return nil
    }

    var canPrepareHistory: Bool { phase == .idle && pendingRow == nil }
    private var atRest: Bool { canPrepareHistory && !interaction.isTrackingOrMoving }
    var restsAtLatest: Bool { atRest && isAtBottom && follow.isFollowingLatest }

    func changed(to phase: ScrollPhase, atBottom: Bool, items: [ChatStreamItem], reduceMotion: Bool) {
        isAtBottom = atBottom
        self.phase = phase
        visibility.setScrollPhase(phase)
        switch phase {
        case .interacting:
            pending = nil
            follow.beginUserScroll()
            follow.userScrollMoved(atBottom: atBottom)
        case .idle:
            let away: TranscriptFollowState.Rest = visibility.isFarFromLatest ? .reading : .nearby
            if follow.endUserScroll(at: atBottom ? .latest : away, of: items), atRest {
                scrollToBottom()
            }
            if case .latest = pending {
                pending = nil
                correctLatest(reduceMotion: reduceMotion, hasNewer: items.endsAtNewerHistoryEdge)
            }
        default: break
        }
    }

    func measuredBottom(_ atBottom: Bool, reduceMotion: Bool, hasNewer: Bool) {
        isAtBottom = atBottom
        follow.userScrollMoved(atBottom: atBottom)
        if !atBottom { correctLatest(reduceMotion: reduceMotion, hasNewer: hasNewer) }
    }

    var restingTarget: TranscriptReadingTarget? {
        guard atRest, !follow.isFollowingLatest else { return nil }
        return visibility.readingTarget()
    }

    func didMount(_ ids: Set<String>) {
        mountedRowIDs = ids
        visibility.retainRows(ids)
        if let pendingRow, !ids.contains(pendingRow) { pending = nil }
    }

    func didShow(_ ids: Set<String>) {
        visibility.setVisibleRowIDs(ids)
        if let pendingRow, ids.contains(pendingRow) { pending = nil }
    }

    func beginVisit(showing items: [ChatStreamItem]) {
        interaction.stop()
        finishBatch()
        pending = nil
        phase = .idle
        isAtBottom = true
        follow.followLatest()
        reveal = returningReveal(of: rowProjection.rows(for: items))
        scrollToBottom()
    }

    private func returningReveal(of rows: [TranscriptRow]) -> Reveal {
        guard let start = revealedStart(in: rows),
              TranscriptRow.fitsOpening(rows[start...].lazy.filter { !self.mountedRowIDs.contains($0.id) }) else { return .opening }
        return TranscriptRow.exceedsFollowingBudget(rows[start...]) ? .opened(rows[TranscriptRow.followingStart(of: rows)].id) : reveal
    }

    func revealedStart(in rows: [TranscriptRow]) -> Int? {
        switch reveal {
        case .opening: nil
        case .opened(let rowID), .revealing(let rowID): rows.lastIndex { $0.id == rowID }
        case .complete(let firstMessageID): TranscriptRow.completeStart(firstMessageID: firstMessageID, in: rows)
        }
    }

    func open(at start: Int, in rows: [TranscriptRow]) {
        guard reveal == .opening else { return }
        reveal = start == 0 ? complete(rows) : .opened(rows[start].id)
    }

    func receivedFirstMessage(_ id: String?) {
        if case .complete(firstMessageID: nil) = reveal { reveal = .complete(firstMessageID: id) }
    }

    func revealRequestedRow(_ request: TranscriptRowRequest, in rows: [TranscriptRow], before end: Int) {
        guard !Task.isCancelled, let index = rows.firstIndex(where: { $0.id == request.rowID }), index < end else { return }
        mount(from: index, in: rows)
    }

    func finishBatch() {
        batchFloorRowID = nil
    }

    func insertHistory(from start: Int, floor: Int, in rows: [TranscriptRow]) async -> Insertion {
        guard !Task.isCancelled, canPrepareHistory else { return .finished }
        guard atRest else {
            await interaction.waitForRest()
            return .replan
        }
        let target = restingTarget
        guard follow.isFollowingLatest || target != nil else {
            finishBatch()
            return .finished
        }
        batchFloorRowID = start > floor ? rows[floor].id : nil
        mount(from: start, in: rows)
        if let target { scroll(to: target.rowID, anchor: target.anchor) }
        return .finished
    }

    func trimHistory(in rows: [TranscriptRow], start: Int) {
        guard atRest, !follow.isUserScrolling else { return }
        if follow.isFollowingLatest {
            PerfBuild.count("trimToLatest")
            guard TranscriptRow.exceedsFollowingBudget(rows[start...]) else { return }
            let latest = TranscriptRow.followingStart(of: rows)
            guard latest > start else { return }
            finishBatch()
            reveal = .opened(rows[latest].id)
        } else {
            guard let firstVisible = rows.firstIndex(where: { visibility.visibleRowIDs.contains($0.id) }),
                  firstVisible > start, TranscriptRow.exceedsFollowingBudget(rows[start..<firstVisible]),
                  let target = visibility.readingTarget() else { return }
            let retained = TranscriptRow.batchStart(before: firstVisible, in: rows)
            guard retained > start, visibility.canTrimReadingPrefix(rows[retained..<firstVisible]) else { return }
            finishBatch()
            mount(from: retained, in: rows)
            scroll(to: target.rowID, anchor: target.anchor)
        }
    }

    func restore(_ target: TranscriptReadingTarget) {
        guard atRest, !follow.isFollowingLatest else { return }
        scroll(to: target.rowID, anchor: target.anchor)
    }

    func navigate(_ request: TranscriptRowRequest, reduceMotion: Bool) {
        follow.revealRow()
        pending = visibility.visibleRowIDs.contains(request.rowID) ? nil : .row(request.rowID)
        let animates = request.motion == .animated && !reduceMotion
        var transaction = Transaction(animation: animates ? .smooth(duration: 0.5) : nil)
        transaction.disablesAnimations = !animates
        withTransaction(transaction) { scroll(to: request.rowID, anchor: request.anchor) }
    }

    func showTimeline(_ id: String) {
        guard !follow.isFollowingLatest, !follow.waitsForGrowth else { return }
        pending = nil
        scroll(to: id, anchor: nil)
    }

    func showLatest(reduceMotion: Bool) {
        interaction.stop()
        follow.followLatest()
        pending = .latest
        withAnimation(reduceMotion ? nil : visibility.isFarFromLatest ? .smooth : AppControlMotion.move) { scrollToBottom() }
    }

    func tailGrew(showLatest: () -> Void, reduceMotion: Bool, hasNewer: Bool) {
        if follow.waitsForGrowth, atRest {
            showLatest()
        } else {
            correctLatest(reduceMotion: reduceMotion, hasNewer: hasNewer)
        }
    }

    private func correctLatest(reduceMotion: Bool, hasNewer: Bool) {
        guard follow.isFollowingLatest, !follow.isUserScrolling, !isAtBottom, !hasNewer, pendingRow == nil else { return }
        guard phase == .idle else {
            pending = .latest
            return
        }
        guard atRest else { return }
        PerfBuild.count("correctLatest")
        withAnimation(reduceMotion ? nil : AppControlMotion.move) { scrollToBottom() }
    }

    private func complete(_ rows: [TranscriptRow]) -> Reveal {
        .complete(firstMessageID: rows.first(where: \.isMessage)?.id)
    }

    private func mount(from start: Int, in rows: [TranscriptRow]) {
        let span = PerfBuild.span("chat.reveal"); defer { span.end() }
        PerfBuild.count("revealRows")
        reveal = start == 0 ? complete(rows) : .revealing(rows[start].id)
    }

    private func scrollToBottom() {
        scroll(to: TranscriptAnchor.bottom, anchor: .bottom)
    }

    private func scroll(to id: String, anchor: UnitPoint?) {
        value.scrollTo(id: id, anchor: anchor)
        requestRevision += 1
    }
}

struct TranscriptPositionBinding: ViewModifier {
    let position: TranscriptPosition

    func body(content: Content) -> some View {
        let _ = position.requestRevision
        PerfBuild.count("transcriptPositionBinding")
        return content.scrollPosition(position.binding)
    }
}
#endif
