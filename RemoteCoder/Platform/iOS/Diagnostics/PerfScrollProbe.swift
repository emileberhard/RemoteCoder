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
        let nearEdgeMs: Double
        let atEdgeMs: Double
        let blankMs: Double
        let largestShift: Double
        let frames: Int
        let lateFrames: Int
        let rowsBefore: Int
        let rowsAfter: Int
        let olderRemains: Bool
        let mounted: Int
        let spans: [String: Span]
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
    private var last: TimeInterval?
    private var fromEnd: CGFloat?
    private var travelled: CGFloat = 0
    private var nearEdge = 0.0
    private var atEdge = 0.0
    private var blank = 0.0
    private var frames = 0
    private var late = 0
    private var largestShift: CGFloat = 0
    private var placed: [String: CGFloat] = [:]

    init(window: UIWindow, hasOlder: @escaping () -> Bool) throws(Failure) {
        guard let found = Self.transcript(in: window) else { throw .noTranscript }
        scrollView = found
        container = found as? TranscriptScrollContainer
        self.hasOlder = hasOlder
    }

    enum Failure: Error { case noTranscript }

    func start() {
        PerfBuild.resetSpans()
        let link = UIUpdateLink(view: scrollView)
        link.requiresContinuousUpdates = true
        link.addAction(to: .beforeCADisplayLinkDispatch) { [weak self] _, info in self?.sample(at: info.modelTime) }
        link.isEnabled = true
        self.link = link
    }

    func finish(thread: String, arm: String, seconds: Double, rowsBefore: Int, rowsAfter: Int) -> Report {
        link?.isEnabled = false
        let names = ["rows.mount", "rows.measure", "rows.layout", "rows.geometry", "rows.update", "chat.reveal", "layout.measureMiss"]
        var spans: [String: Span] = [:]
        let records = PerfBuild.spanSnapshot().records
        for name in names {
            let values = records.filter { "\($0.name)" == name }.map { Double($0.endNanoseconds - $0.startNanoseconds) / 1e6 }.sorted()
            guard let largest = values.last else { continue }
            spans[name] = Span(count: values.count, p50: values[values.count / 2], p95: values[values.count * 95 / 100], max: largest, total: values.reduce(0, +))
        }
        return Report(thread: String(thread.suffix(8)), arm: arm, seconds: seconds, screensTravelled: travelled / scrollView.bounds.height,
            nearEdgeMs: nearEdge * 1000, atEdgeMs: atEdge * 1000, blankMs: blank * 1000, largestShift: largestShift, frames: frames,
            lateFrames: late, rowsBefore: rowsBefore, rowsAfter: rowsAfter, olderRemains: hasOlder(), mounted: PerfBuild.gauges["transcriptSubviews"] ?? 0,
            spans: spans)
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
            if edge <= 1 { atEdge += elapsed }
        }
        guard let container else { return }
        if container.blankHeightForBench > 40 { blank += elapsed }
        let next = container.placedRowsForBench
        for (id, y) in next { if let previous = placed[id] { largestShift = max(largestShift, abs(y - previous)) } }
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
