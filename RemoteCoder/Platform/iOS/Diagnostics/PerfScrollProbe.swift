#if RC_PERF_HARNESS
import QuartzCore
import UIKit

@MainActor
final class PerfScrollProbe {
    struct Report: Encodable {
        let thread: String
        let arm: String
        let seconds: Double
        let screensTravelled: Double
        let screensAbove: Double
        let nearEdgeMs: Double
        let atEdgeMs: Double
        let blankMs: Double
        let unrenderedMs: Double
        let largestShift: Double
        let frames: Int
        let lateFrames: Int
        let rowsBefore: Int
        let rowsAfter: Int
        let olderRemains: Bool
        let mounted: Int
        let spans: [String: Span]
        let shifts: [String]
        let timeline: [String]
        let slowMounts: [String]
    }

    struct Span: Encodable {
        let count: Int
        let p50: Double
        let p95: Double
        let max: Double
        let total: Double
    }

    private let scrollView: UIScrollView
    private let container: TranscriptScrollContainer?
    private let hasOlder: () -> Bool
    private var link: UIUpdateLink?
    private var above: CGFloat = 0
    private var last: TimeInterval?
    private var fromEnd: CGFloat?
    private var travelled: CGFloat = 0
    private var nearEdge = 0.0
    private var atEdge = 0.0
    private var blank = 0.0
    private var unrendered = 0.0
    private var frames = 0
    private var late = 0
    private var largestShift: CGFloat = 0
    private var placed: [String: TranscriptScrollContainer.PlacedRowForBench] = [:]
    private var shifts: [String] = []
    private var began: UInt64 = 0
    private var edges: [Double] = []

    init(window: UIWindow, hasOlder: @escaping () -> Bool) throws(Failure) {
        guard let found = Self.transcript(in: window) else { throw .noTranscript }
        scrollView = found
        container = found as? TranscriptScrollContainer
        self.hasOlder = hasOlder
    }

    enum Failure: Error { case noTranscript }

    func returnToLatest() { container?.showLatest(animated: false) }

    func start() {
        PerfBuild.resetSpans()
        container?.slowMountsForBench = []
        began = PerfBuild.uptimeNanoseconds()
        above = container?.loadedAboveForBench ?? scrollView.contentOffset.y
        let link = UIUpdateLink(view: scrollView)
        link.addAction(to: .beforeCADisplayLinkDispatch) { [weak self] _, info in self?.sample(at: info.modelTime) }
        link.requiresContinuousUpdates = true
        link.isEnabled = true
        self.link = link
    }

    func finish(thread: String, arm: String, seconds: Double, rowsBefore: Int, rowsAfter: Int) -> Report {
        link?.isEnabled = false
        let names = ["rows.mount", "rows.measure", "rows.layout", "rows.geometry", "rows.update", "history.items", "history.metadata", "history.apply", "chat.reveal", "layout.measureMiss"]
        var spans: [String: Span] = [:]
        let records = PerfBuild.spanSnapshot().records
        for name in names {
            let values = records.filter { "\($0.name)" == name }.map { Double($0.endNanoseconds - $0.startNanoseconds) / 1e6 }.sorted()
            guard let largest = values.last else { continue }
            spans[name] = Span(count: values.count, p50: values[values.count / 2], p95: values[values.count * 95 / 100], max: largest, total: values.reduce(0, +))
        }
        func milliseconds(_ time: UInt64) -> Int { Int((Double(time) - Double(began)) / 1e6) }
        let timeline = records.filter { "\($0.name)".hasPrefix("history.") && "\($0.name)" != "history.metadata" }
            .map { "\("\($0.name)" == "history.items" ? "read" : "apply") \(milliseconds($0.startNanoseconds))-\(milliseconds($0.endNanoseconds))" }
            + edges.map { "edge \(Int($0))" }
        return Report(thread: String(thread.suffix(8)), arm: arm, seconds: seconds, screensTravelled: travelled / scrollView.bounds.height,
            screensAbove: above / scrollView.bounds.height,
            nearEdgeMs: nearEdge * 1000, atEdgeMs: atEdge * 1000, blankMs: blank * 1000, unrenderedMs: unrendered * 1000,
            largestShift: largestShift, frames: frames,
            lateFrames: late, rowsBefore: rowsBefore, rowsAfter: rowsAfter, olderRemains: hasOlder(), mounted: PerfBuild.gauges["transcriptSubviews"] ?? 0,
            spans: spans, shifts: shifts, timeline: timeline, slowMounts: container?.slowMountsForBench ?? [])
    }

    private func sample(at time: TimeInterval) {
        defer { last = time }
        let end = scrollView.contentSize.height - scrollView.contentOffset.y
        if let fromEnd, end > fromEnd { travelled += end - fromEnd }
        fromEnd = end
        guard let last else { return }
        let elapsed = time - last
        frames += 1
        if elapsed > 1.5 / 60 { late += 1 }
        let edge = container?.loadedAboveForBench ?? scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        if hasOlder() || container == nil {
            if edge < scrollView.bounds.height { nearEdge += elapsed }
            if edge <= 1 {
                atEdge += elapsed
                if edges.count < 60 { edges.append(Double(PerfBuild.uptimeNanoseconds() - began) / 1e6) }
            }
        }
        guard let container else { return }
        if edge > 0 || hasOlder(), container.blankHeightForBench > 40 {
            blank += elapsed
            if container.waitsForRenderForBench { unrendered += elapsed }
        }
        let next = container.placedRowsForBench
        for (id, row) in next { largestShift = max(largestShift, abs(row.minY - (placed[id]?.minY ?? row.minY))) }
        let moved = next.filter { id, row in placed[id].map { abs(row.minY - $0.minY) > 1 } == true }
        if !moved.isEmpty, shifts.count < 8 {
            let arrived = next.filter { placed[$0.key] == nil }.map { "+\($0.value.kind) \($0.value.height)" }
            let left = placed.filter { next[$0.key] == nil }.map { "-\($0.value.kind) \($0.value.height)" }
            let grown = next.compactMap { id, row in placed[id].flatMap { row.height == $0.height ? nil : "\(row.kind) \($0.height)>\(row.height)" } }
            shifts.append("\(moved.count) of \(next.count) moved; \((grown + arrived + left).joined(separator: " | "))")
        }
        placed = next
    }

    private static func transcript(in window: UIWindow) -> UIScrollView? {
        var pending: [UIView] = [window]
        var best: UIScrollView?
        while let view = pending.popLast() {
            guard !view.isHidden, view.alpha > 0 else { continue }
            if let scroll = view as? TranscriptScrollContainer { return scroll }
            if let scroll = view as? UIScrollView, !(scroll is UITextView), scroll.bounds.width > window.bounds.width * 0.9,
               window.bounds.intersects(scroll.convert(scroll.bounds, to: window)),
               scroll.convert(scroll.bounds, to: window).minX > -1, scroll.bounds.height > best?.bounds.height ?? 0 { best = scroll }
            pending += view.subviews
        }
        return best
    }
}
#endif
