import SwiftUI
import UIKit

@MainActor
final class TranscriptScrollInteraction {
    weak var scrollView: UIScrollView?

    var isTrackingOrMoving: Bool {
        guard let scrollView else { return false }
        return scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating || scrollView.isScrollAnimating
    }

    func waitForRest() async {
        guard let scrollView else { return }
        let (idle, completion) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let updates = UIUpdateLink(view: scrollView) { [weak self] _, _ in
            if self?.isTrackingOrMoving != true { completion.finish() }
        }
        updates.isEnabled = true
        defer { updates.isEnabled = false }
        for await _ in idle {}
    }

    func stop() {
        guard let scrollView else { return }
        let pan = scrollView.panGestureRecognizer
        pan.isEnabled = false
        pan.isEnabled = true
        scrollView.stopScrollingAndZooming()
    }
}

struct TranscriptScrollInteractionAnchor: UIViewRepresentable {
    let interaction: TranscriptScrollInteraction

    func makeUIView(context: Context) -> AnchorView { AnchorView(interaction: interaction) }

    func updateUIView(_ view: AnchorView, context: Context) {}

    final class AnchorView: UIView {
        private let interaction: TranscriptScrollInteraction

        init(interaction: TranscriptScrollInteraction) {
            self.interaction = interaction
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            interaction.scrollView = sequence(first: self as UIView, next: \.superview).lazy.compactMap { $0 as? UIScrollView }.first
        }
    }
}
