import SwiftUI

enum TranscriptLayout {
    static let spacing: CGFloat = 12
    nonisolated static let rowInset: CGFloat = 8

    static func isFarFromLatest(latestEnd: CGFloat, visibleBottom: CGFloat, viewportHeight: CGFloat) -> Bool {
        latestEnd - visibleBottom > viewportHeight / 2
    }

    static func tailPadding(heights: [CGFloat], latestTurnIndex: Int?, minimumTurnHeight: CGFloat) -> CGFloat {
        guard let start = latestTurnIndex, start < heights.count - 1 else { return 0 }
        let turn = heights[start..<(heights.count - 1)]
        let height = turn.reduce(0, +) + Self.spacing * CGFloat(max(0, turn.count - 1))
        return max(0, minimumTurnHeight - height)
    }
}

#if os(macOS)
struct TranscriptRowLayout: Layout {
    typealias Cache = [CGFloat?: CGSize]

    func makeCache(subviews: Subviews) -> Cache { [:] }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        PerfBuild.count("row.invalidate")
        cache.removeAll(keepingCapacity: true)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        if let size = cache[width] {
            PerfBuild.count("row.cacheHit")
            return size
        }
        PerfBuild.count("row.measure")
        let span = PerfBuild.span("layout.rowMiss"); defer { span.end() }
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
        let size = CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).max() ?? 0)
        if cache.count >= 2 { cache.removeAll(keepingCapacity: true) }
        cache[width] = size
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        for subview in subviews {
            subview.place(at: bounds.origin, anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout Cache) -> CGFloat? { nil }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout Cache) -> CGFloat? { nil }
}

struct TranscriptViewport: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        }
    }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
}
#endif
