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

    func makeUIView(context: Context) -> AnchorView {
        AnchorView(interaction: interaction, crossfade: context.environment.transcriptCrossfade)
    }

    func updateUIView(_ view: AnchorView, context: Context) {}

    final class AnchorView: UIView {
        private let interaction: TranscriptScrollInteraction
        private let crossfade: TranscriptCrossfade?

        init(interaction: TranscriptScrollInteraction, crossfade: TranscriptCrossfade?) {
            self.interaction = interaction
            self.crossfade = crossfade
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            let messages = sequence(first: self as UIView, next: \.superview).first { $0.superview is UIScrollView }
            interaction.scrollView = messages?.superview as? UIScrollView
            if let messages { crossfade?.arrive(messages) }
        }
    }
}
