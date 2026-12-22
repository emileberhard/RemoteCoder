#if RC_PERF_HARNESS
import UIKit

@MainActor
final class PerformanceReplayDrawerView: UIView {
    let motion: DrawerMotion
    let begin: (UIView) -> Void
    let track: (CGFloat) -> Void
    let end: (CGFloat) -> Void
    let cancel: () -> Void
    let reset: () -> Void

    init(motion: DrawerMotion, begin: @escaping (UIView) -> Void, track: @escaping (CGFloat) -> Void,
         end: @escaping (CGFloat) -> Void, cancel: @escaping () -> Void, reset: @escaping () -> Void) {
        self.motion = motion
        self.begin = begin
        self.track = track
        self.end = end
        self.cancel = cancel
        self.reset = reset
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { return nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            PerfHarness.shared.installDrawer(self)
        } else {
            PerfHarness.shared.removeDrawer(self)
        }
    }
}
#endif
