import QuartzCore
import SwiftUI
import UIKit
import os

struct ConversationDrawer<Content: View, Sidebar: View>: View {
    private let presentation: DrawerPresentation
    private let content: Content
    private let sidebar: Sidebar
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    init(presentation: DrawerPresentation, @ViewBuilder content: () -> Content, @ViewBuilder sidebar: () -> Sidebar) {
        self.presentation = presentation
        self.content = content()
        self.sidebar = sidebar()
    }

    var body: some View {
        DrawerPanels(presentation: presentation, offersRowPress: !voiceOver, content: content.environment(presentation), sidebar: sidebar)
            .ignoresSafeArea()
            .background { DrawerBackground() }
    }
}

private struct DrawerPanels<Content: View, Sidebar: View>: UIViewControllerRepresentable {
    let presentation: DrawerPresentation
    let offersRowPress: Bool
    let content: Content
    let sidebar: Sidebar

    @MainActor
    final class Panels {
        let motion: DrawerMotion
        var content: UIHostingController<Content>?
        var sidebar: UIHostingController<DrawerSidebar<Sidebar>>?

        init(motion: DrawerMotion) { self.motion = motion }
    }

    func makeCoordinator() -> Panels { Panels(motion: DrawerMotion(isOpen: presentation.isOpen)) }

    func makeUIViewController(context: Context) -> DrawerViewController {
        let panels = context.coordinator
        let content = UIHostingController(rootView: content)
        let sidebar = UIHostingController(rootView: sidebar(panels.motion))
        panels.content = content
        panels.sidebar = sidebar
        return DrawerViewController(presentation: presentation, motion: panels.motion, content: content, sidebar: sidebar)
    }

    func updateUIViewController(_ drawer: DrawerViewController, context: Context) {
        let panels = context.coordinator
        panels.content?.rootView = content
        panels.sidebar?.rootView = sidebar(panels.motion)
    }

    private func sidebar(_ motion: DrawerMotion) -> DrawerSidebar<Sidebar> {
        DrawerSidebar(motion: offersRowPress ? motion : nil, content: sidebar)
    }
}

private struct DrawerSidebar<Content: View>: View {
    let motion: DrawerMotion?
    let content: Content

    var body: some View { content.environment(\.drawerMotion, motion) }
}

@MainActor
protocol DrawerSidebarHost: UIViewController {
    var safeAreaRegions: SafeAreaRegions { get set }
}

extension UIHostingController: DrawerSidebarHost {}

final class DrawerViewController: UIViewController, DrawerSurface, DrawerContainer, UIGestureRecognizerDelegate {
    private static let cornerRadius: CGFloat = 32
    private static let dimming: CGFloat = 0.12
    private static let sidebarTravel: CGFloat = 24
    private static let tappableOffset: CGFloat = 8
    private static let slideKey = "drawer-slide"

    private let presentation: DrawerPresentation
    private let motion: DrawerMotion
    private let content: UIViewController
    private let sidebar: any DrawerSidebarHost
    private let card = UIView()
    private let scrim = UIControl()
    private let hapticOwner = UUID()
    private var width: CGFloat = 0
    private var reportedPose: Pose?
    private var dragBeganOpen = false
    #if RC_PERF_HARNESS
    private lazy var replay = PerformanceReplayDrawerView(
        motion: motion, begin: { [unowned self] in beginDragging(in: $0) }, track: { [unowned self] in motion.track(by: $0) },
        end: { [unowned self] in endDragging(velocity: $0) }, cancel: { [unowned self] in cancelDragging() },
        reset: { [unowned self] in motion.move(open: presentation.isOpen, animated: false) })
    #endif

    init(presentation: DrawerPresentation, motion: DrawerMotion, content: UIViewController, sidebar: any DrawerSidebarHost) {
        self.presentation = presentation
        self.motion = motion
        self.content = content
        self.sidebar = sidebar
        super.init(nibName: nil, bundle: nil)
        motion.surface = self
        motion.onRest = { [presentation] open in
            presentation.rest(open: open)
            if open { HapticService.shared.prepareButtonPress() }
        }
        presentation.container = self
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = DrawerView { [unowned self] in hitDuringSlide(at: $0, with: $1) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        card.clipsToBounds = true
        card.layer.cornerCurve = .continuous
        scrim.backgroundColor = UIColor.black.withAlphaComponent(Self.dimming)
        scrim.layer.cornerRadius = Self.cornerRadius
        scrim.layer.cornerCurve = .continuous
        scrim.accessibilityLabel = "Close conversations"
        scrim.accessibilityIdentifier = "close-conversations"
        scrim.accessibilityTraits = .button
        scrim.accessibilityActivateBlock = { [presentation] in
            presentation.move(open: false)
            return true
        }
        scrim.addAction(UIAction { [presentation] _ in presentation.move(open: false) }, for: [.touchUpInside, .touchUpOutside])
        embed(sidebar, in: view)
        view.addSubview(card)
        embed(content, in: card)
        card.addSubview(scrim)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.delegate = self
        view.addGestureRecognizer(pan)
        #if RC_PERF_HARNESS
        view.addSubview(replay)
        #endif
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) { (drawer: Self, _: UITraitCollection) in
            drawer.updateHairline()
        }
        updateHairline()
        updateAccess(open: presentation.isOpen)
    }

    private func embed(_ child: UIViewController, in container: UIView) {
        addChild(child)
        child.view.backgroundColor = .clear
        container.addSubview(child.view)
        child.didMove(toParent: self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        let previousWidth = width
        width = min(330, max(288, bounds.width * 0.76), max(0, bounds.width - 44))
        position(sidebar.view, in: CGRect(x: 0, y: 0, width: width, height: bounds.height))
        for panel in [card, content.view as UIView, scrim] { position(panel, in: bounds) }
        if !isSliding {
            place(at: motion.progress)
        } else if width != previousWidth {
            motion.move(open: motion.headsOpen, animated: false)
        }
    }

    private func position(_ panel: UIView, in frame: CGRect) {
        let bounds = CGRect(origin: .zero, size: frame.size)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if panel.bounds != bounds { panel.bounds = bounds }
        if panel.center != center { panel.center = center }
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        if let resting = motion.restingOpen { presentation.rest(open: resting) }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        HapticService.shared.cancelInteraction(owner: hapticOwner)
    }

    override func accessibilityPerformEscape() -> Bool {
        guard presentation.isOpen else { return false }
        presentation.move(open: false)
        return true
    }

    private func updateHairline() {
        scrim.layer.borderWidth = traitCollection.userInterfaceStyle == .dark ? 1 / traitCollection.displayScale : 0
        scrim.layer.borderColor = UIColor(Color.appHairline).resolvedColor(with: traitCollection).cgColor
    }

    private func updateAccess(open: Bool) {
        scrim.isUserInteractionEnabled = open
        scrim.isAccessibilityElement = open
        content.view.accessibilityElementsHidden = open
        sidebar.view.accessibilityElementsHidden = !open
        sidebar.safeAreaRegions = open ? .all : .container
    }

    var headsOpen: Bool { motion.headsOpen }

    func slide(open: Bool) {
        guard open != motion.headsOpen else { return }
        HapticService.shared.cancelInteraction(owner: hapticOwner)
        motion.move(open: open, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    func setOpen(_ open: Bool) {
        slide(open: open)
        updateAccess(open: open)
        if let resting = motion.restingOpen { presentation.rest(open: resting) }
        UIAccessibility.post(notification: .screenChanged, argument: open ? sidebar.view : content.view)
    }

    func handOffMotion() {
        guard card.layer.animation(forKey: Self.slideKey)?.beginTime == 0 else { return }
        CATransaction.flush()
    }

    private struct Pose: Equatable {
        let card: CGFloat
        let sidebar: CGFloat
        let dimming: CGFloat
    }

    private func pose(at progress: CGFloat) -> Pose {
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let reveal = motion.restingOpen == true ? 1 : progress
        return Pose(card: width * progress, sidebar: -(reduceMotion ? width : Self.sidebarTravel) * (1 - reveal), dimming: progress)
    }

    private var slidingLayers: [CALayer] { [card.layer, sidebar.view.layer, scrim.layer] }

    private var isSliding: Bool { card.layer.animation(forKey: Self.slideKey) != nil }

    var slideElapsed: TimeInterval {
        guard let animation = card.layer.animation(forKey: Self.slideKey) else { return .infinity }
        guard animation.beginTime > 0 else { return 0 }
        return max(0, card.layer.convertTime(CACurrentMediaTime(), from: nil) - animation.beginTime)
    }

    func place(at progress: CGFloat) {
        for layer in slidingLayers { layer.removeAnimation(forKey: Self.slideKey) }
        let pose = pose(at: progress)
        apply(pose, isRounded: progress > 0)
        report(motion.restingOpen == nil ? nil : pose)
    }

    func slide(_ slide: DrawerSlide, completion: @escaping @MainActor () -> Void) {
        guard width > 0 else {
            place(at: slide.to)
            return completion()
        }
        let start = pose(at: slide.from)
        let end = pose(at: slide.to)
        let movements: [(CALayer, String, CGFloat, CGFloat)] = [
            (sidebar.view.layer, "transform.translation.x", start.sidebar, end.sidebar),
            (scrim.layer, "opacity", start.dimming, end.dimming),
            (card.layer, "transform.translation.x", start.card, end.card),
        ]
        apply(end, isRounded: true)
        report(nil)
        for (layer, keyPath, from, to) in movements {
            let animation = CASpringAnimation(keyPath: keyPath)
            animation.mass = slide.spring.mass
            animation.stiffness = slide.spring.stiffness
            animation.damping = slide.spring.damping
            animation.initialVelocity = slide.relativeVelocity
            animation.fromValue = from
            animation.toValue = to
            animation.duration = slide.duration
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            if layer === card.layer { animation.delegate = SlideEnd(action: completion) }
            layer.add(animation, forKey: Self.slideKey)
        }
    }

    private func apply(_ pose: Pose, isRounded: Bool) {
        card.layer.setAffineTransform(translation(pose.card))
        sidebar.view.layer.setAffineTransform(translation(pose.sidebar))
        scrim.alpha = pose.dimming
        let radius = isRounded ? Self.cornerRadius : 0
        guard card.layer.cornerRadius != radius else { return }
        if !UIAccessibility.isReduceMotionEnabled {
            let corner = CABasicAnimation(keyPath: "cornerRadius")
            corner.fromValue = card.layer.presentation()?.cornerRadius ?? card.layer.cornerRadius
            corner.duration = 0.2
            corner.timingFunction = CAMediaTimingFunction(name: .easeOut)
            card.layer.add(corner, forKey: "corner")
        }
        card.layer.cornerRadius = radius
    }

    private func report(_ resting: Pose?) {
        guard reportedPose != resting else { return }
        reportedPose = resting
        guard resting != nil else { return }
        for panel in [card, sidebar.view as UIView] {
            let place = panel.transform
            panel.layer.setAffineTransform(place.translatedBy(x: 1, y: 0))
            panel.transform = place
        }
    }

    private func translation(_ distance: CGFloat) -> CGAffineTransform {
        let scale = traitCollection.displayScale
        return CGAffineTransform(translationX: (distance * scale).rounded() / scale, y: 0)
    }

    private func hitDuringSlide(at point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isSliding, let drawn = card.layer.presentation() else { return nil }
        if drawn.frame.contains(point) {
            if motion.headsOpen { return scrim }
            return drawn.frame.minX > Self.tappableOffset ? card : nil
        }
        return sidebar.view.hitTest(view.convert(point, to: sidebar.view), with: event)
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        if pan.state == .began, motion.restingOpen == nil { pan.setTranslation(.zero, in: view) }
        let translation = pan.translation(in: view).x / max(width, 1)
        switch pan.state {
        case .began:
            beginDragging(in: view)
            motion.track(by: translation)
        case .changed:
            motion.track(by: translation)
        case .ended:
            HapticService.shared.signposter.emitEvent("drawer-gesture-end")
            endDragging(velocity: pan.velocity(in: view).x / max(width, 1))
        case .cancelled:
            cancelDragging()
        default:
            break
        }
    }

    private func beginDragging(in view: UIView) {
        HapticService.shared.beginSelectionInteraction(owner: hapticOwner, in: view)
        dragBeganOpen = motion.headsOpen
        motion.beginTracking()
        if !dragBeganOpen { presentation.leaveClosed() }
    }

    private func endDragging(velocity: CGFloat) {
        let progress = motion.progress
        guard let open = motion.release(velocity: velocity) else {
            HapticService.shared.cancelInteraction(owner: hapticOwner)
            return
        }
        if let event = DrawerDragHaptics.event(initialOpen: dragBeganOpen, open: open, progress: progress) {
            HapticService.shared.playInteraction(event, owner: hapticOwner)
        }
        HapticService.shared.finishInteraction(owner: hapticOwner)
        presentation.move(open: open)
    }

    private func cancelDragging() {
        HapticService.shared.cancelInteraction(owner: hapticOwner)
        endDragging(velocity: 0)
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
        let translation = pan.translation(in: view)
        guard abs(translation.x) > abs(translation.y) else { return false }
        return translation.x > 0 ? motion.restingOpen != true && motion.progress < 1 : motion.progress > 0
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        Self.scrollAxis(of: other) == .horizontal
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        Self.scrollAxis(of: other) == .vertical
    }

    private static func scrollAxis(of recognizer: UIGestureRecognizer) -> Axis? {
        guard let scrollView = recognizer.view as? UIScrollView, recognizer === scrollView.panGestureRecognizer else { return nil }
        let insets = scrollView.adjustedContentInset
        let overflowsHorizontally = scrollView.contentSize.width + insets.left + insets.right > scrollView.bounds.width
        return scrollView.alwaysBounceHorizontal || overflowsHorizontally ? .horizontal : .vertical
    }
}

private final class DrawerView: UIView {
    private let redirectedHit: (CGPoint, UIEvent?) -> UIView?

    init(redirectedHit: @escaping (CGPoint, UIEvent?) -> UIView?) {
        self.redirectedHit = redirectedHit
        super.init(frame: .zero)
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        redirectedHit(point, event) ?? super.hitTest(point, with: event)
    }
}

private nonisolated final class SlideEnd: NSObject, CAAnimationDelegate {
    private let action: @MainActor () -> Void

    init(action: @escaping @MainActor () -> Void) { self.action = action }

    func animationDidStop(_ animation: CAAnimation, finished: Bool) {
        MainActor.assumeIsolated { [action] in action() }
    }
}
