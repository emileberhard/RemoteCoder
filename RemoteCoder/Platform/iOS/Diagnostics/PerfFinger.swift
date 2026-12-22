#if RC_PERF_HARNESS
import Darwin
import ObjectiveC
import UIKit

@objc protocol PerfHIDEvent: NSObjectProtocol {}

@objc private protocol PerfTouchApplication: NSObjectProtocol {
    @objc(_enqueueHIDEvent:) func enqueue(_ event: any PerfHIDEvent)
}

@objc private protocol PerfTouchWindow: NSObjectProtocol {
    @objc(_contextId) var contextId: UInt32 { get }
}

@MainActor
final class PerfFinger {
    private enum Phase { case down, move, up }

    private typealias Hand = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32, UInt32, UInt32, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, Bool, Bool, CFOptionFlags) -> any PerfHIDEvent
    private typealias Tip = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, Bool, Bool, CFOptionFlags) -> any PerfHIDEvent
    private typealias Append = @convention(c) (any PerfHIDEvent, any PerfHIDEvent, CFOptionFlags) -> Void
    private typealias SetInteger = @convention(c) (any PerfHIDEvent, UInt32, Int) -> Void
    private typealias SetFloat = @convention(c) (any PerfHIDEvent, UInt32, CGFloat) -> Void
    private typealias SetSender = @convention(c) (any PerfHIDEvent, UInt64) -> Void
    private typealias SetDigitizer = @convention(c) (any PerfHIDEvent, UInt32, Bool, Bool, CFString?, CFTimeInterval, Float) -> Void

    private let hand: Hand
    private let tip: Tip
    private let append: Append
    private let setInteger: SetInteger
    private let setFloat: SetFloat
    private let setSender: SetSender
    private let setDigitizer: SetDigitizer
    private let window: UIWindow
    private var motion: UIUpdateLink?

    init(window: UIWindow) {
        self.window = window
        let kit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
        let board = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW)
        hand = unsafeBitCast(dlsym(kit, "IOHIDEventCreateDigitizerEvent"), to: Hand.self)
        tip = unsafeBitCast(dlsym(kit, "IOHIDEventCreateDigitizerFingerEvent"), to: Tip.self)
        append = unsafeBitCast(dlsym(kit, "IOHIDEventAppendEvent"), to: Append.self)
        setInteger = unsafeBitCast(dlsym(kit, "IOHIDEventSetIntegerValue"), to: SetInteger.self)
        setFloat = unsafeBitCast(dlsym(kit, "IOHIDEventSetFloatValue"), to: SetFloat.self)
        setSender = unsafeBitCast(dlsym(kit, "IOHIDEventSetSenderID"), to: SetSender.self)
        setDigitizer = unsafeBitCast(dlsym(board, "BKSHIDEventSetDigitizerInfo"), to: SetDigitizer.self)
        class_addProtocol(UIApplication.self, PerfTouchApplication.self)
        class_addProtocol(UIWindow.self, PerfTouchWindow.self)
    }

    func drag(from start: CGPoint, to end: CGPoint, seconds: Double) async {
        await withCheckedContinuation { continuation in
            var began: TimeInterval?
            var finished = false
            let link = UIUpdateLink(view: window)
            link.addAction { [self] link, info in
                guard !finished else { return }
                guard let first = began else {
                    began = info.modelTime
                    send(.down, start)
                    return
                }
                let progress = min(1, (info.modelTime - first) / seconds)
                let point = CGPoint(x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)
                send(progress < 1 ? .move : .up, point)
                guard progress >= 1 else { return }
                finished = true
                link.isEnabled = false
                motion = nil
                continuation.resume()
            }
            motion = link
            link.requiresContinuousUpdates = true
            link.isEnabled = true
        }
    }

    private func send(_ phase: Phase, _ point: CGPoint) {
        guard let source = window as? any PerfTouchWindow, let application = UIApplication.shared as? any PerfTouchApplication else { return }
        let now = mach_absolute_time()
        let touching = phase != .up
        let mask: UInt32 = phase == .move ? 4 : 3
        let parent = hand(nil, now, 3, 0, 0, mask, 0, 0, 0, 0, 0, 0, false, touching, 0)
        setInteger(parent, 0xB0019, 1)
        let child = tip(nil, now, 1, 2, mask, point.x, point.y, 0, 0, 0, touching, touching, 0)
        setFloat(child, 0xB0014, 5)
        setFloat(child, 0xB0015, 5)
        append(parent, child, 0)
        setSender(parent, 0x0000_0001_2345_6789)
        setDigitizer(parent, source.contextId, false, false, nil, 0, 0)
        application.enqueue(parent)
    }
}
#endif
