import SwiftUI
import UIKit

extension EnvironmentValues {
    @Entry var transcriptCrossfade: TranscriptCrossfade?
}

@MainActor
protocol TranscriptPageTurning: AnyObject {
    func turn(to destination: TranscriptCrossfade.Destination) -> Bool
    func turnBack()
}

@MainActor
final class TranscriptCrossfade {
    struct Destination {
        let conversation: ConversationAddress
        let items: [ChatStreamItem]
    }

    private static let key = "conversation-crossfade"
    private static let leavingDuration: TimeInterval = 0.2
    private static let overlapDuration: TimeInterval = 0.08
    private static let arrivingDuration: TimeInterval = 0.1

    private weak var messages: UIView?
    private weak var leavingCopy: UIView?
    private var copyFade = 0
    weak var pages: (any TranscriptPageTurning)?

    func leave(for destination: Destination?) {
        if !PerfBuild.isDisabled("pageTurn"), let destination, pages?.turn(to: destination) == true {
            CATransaction.flush()
            #if RC_PERF_HARNESS
            PerfHarness.shared.transcriptTurned()
            #endif
            return
        }
        if let messages { fade(messages, to: 0, during: Self.leavingDuration) }
        CATransaction.flush()
    }

    func stay() {
        pages?.turnBack()
        messages?.layer.removeAnimation(forKey: Self.key)
    }

    func leaves(_ copy: UIView) {
        leavingCopy?.removeFromSuperview()
        leavingCopy = copy
        messages?.layer.removeAnimation(forKey: Self.key)
        messages = nil
        fadeOutCopy(during: Self.leavingDuration)
    }

    func arrive(_ messages: UIView) {
        guard self.messages !== messages else { return }
        self.messages = messages
        fadeOutCopy(during: Self.overlapDuration)
        fade(messages, from: 0, to: 1, during: Self.arrivingDuration)
    }

    private func fadeOutCopy(during duration: TimeInterval) {
        guard let leavingCopy else { return }
        copyFade += 1
        let current = copyFade
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak leavingCopy] in
            guard self?.copyFade == current else { return }
            leavingCopy?.removeFromSuperview()
        }
        fade(leavingCopy, to: 0, during: duration)
        CATransaction.commit()
    }

    private func fade(_ view: UIView, from: Float? = nil, to: Float, during duration: TimeInterval) {
        let fade = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
        fade.fromValue = from ?? view.layer.presentation()?.opacity ?? 1
        fade.toValue = to
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = to == 1
        view.layer.add(fade, forKey: Self.key)
    }
}
