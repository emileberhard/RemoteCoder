import SwiftUI
import UIKit

extension EnvironmentValues {
    @Entry var transcriptCrossfade: TranscriptCrossfade?
}

@MainActor
final class TranscriptCrossfade {
    private static let key = "conversation-crossfade"
    private static let leavingDuration: TimeInterval = 0.08
    private static let arrivingDuration: TimeInterval = 0.1

    private weak var messages: UIView?

    func leave() {
        fade(from: messages?.layer.presentation()?.opacity ?? 1, to: 0, duration: Self.leavingDuration, holds: true)
        CATransaction.flush()
    }

    func stay() {
        messages?.layer.removeAnimation(forKey: Self.key)
    }

    func arrive(_ messages: UIView) {
        guard self.messages !== messages else { return }
        self.messages = messages
        fade(from: 0, to: 1, duration: Self.arrivingDuration, holds: false)
    }

    private func fade(from: Float, to: Float, duration: TimeInterval, holds: Bool) {
        let fade = CABasicAnimation(keyPath: #keyPath(CALayer.opacity))
        fade.fromValue = from
        fade.toValue = to
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.fillMode = holds ? .forwards : .removed
        fade.isRemovedOnCompletion = !holds
        messages?.layer.add(fade, forKey: Self.key)
    }
}
