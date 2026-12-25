#if os(iOS)
import UIKit

@MainActor
final class HostedWindow {
    private let window: UIWindow
    private let previousWindow: UIWindow?

    init(scene: UIWindowScene) {
        previousWindow = scene.keyWindow
        window = UIWindow(windowScene: scene)
    }

    func show(_ controller: UIViewController) {
        window.rootViewController = controller
        window.makeKeyAndVisible()
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
        previousWindow?.makeKey()
    }
}

@MainActor
func layOut(_ view: UIView, frames: Int) async {
    for _ in 0..<frames {
        view.setNeedsLayout()
        view.layoutIfNeeded()
        await DisplayFrame.next()
    }
}

@MainActor
private final class DisplayFrame: NSObject {
    private var continuation: CheckedContinuation<Void, Never>?

    static func next() async {
        let frame = DisplayFrame()
        let link = CADisplayLink(target: frame, selector: #selector(shown))
        await withCheckedContinuation {
            frame.continuation = $0
            link.add(to: .main, forMode: .common)
        }
        link.invalidate()
    }

    @objc private func shown() {
        continuation?.resume()
        continuation = nil
    }
}
#else
import AppKit

@MainActor
final class HostedWindow {
    private let window: NSWindow

    init(size: CGSize = CGSize(width: 390, height: 844)) {
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
    }

    func show(_ controller: NSViewController) {
        let size = window.frame.size
        window.contentViewController = controller
        window.setContentSize(size)
        window.orderFrontRegardless()
        window.layoutIfNeeded()
    }

    func close() {
        window.contentViewController = nil
        window.close()
    }
}
#endif
