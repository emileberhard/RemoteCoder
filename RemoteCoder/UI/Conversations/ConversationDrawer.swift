import QuartzCore
import SwiftUI
import UIKit
import os

struct ConversationDrawer<Content: View, Sidebar: View>: View {
    private let presentation: DrawerPresentation
    private let content: Content
    private let sidebar: Sidebar

    @State private var motion: DrawerMotion
    @State private var committedOpen: Bool
    @State private var dragInitiallyOpen = false
    @State private var hapticOwner = UUID()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.displayScale) private var displayScale

    init(
        presentation: DrawerPresentation,
        @ViewBuilder content: () -> Content,
        @ViewBuilder sidebar: () -> Sidebar
    ) {
        self.presentation = presentation
        self.content = content()
        self.sidebar = sidebar()
        _motion = State(initialValue: DrawerMotion(isOpen: presentation.isOpen))
        _committedOpen = State(initialValue: presentation.isOpen)
    }

    var body: some View {
        GeometryReader { geometry in
            let width = min(330, max(288, geometry.size.width * 0.76), max(0, geometry.size.width - 44))
            let progress = motion.progress

            ZStack(alignment: .leading) {
                sidebar
                    .environment(voiceOver ? nil : motion)
                    .frame(width: width, height: geometry.size.height)
                    .offset(x: pixelAligned(-(reduceMotion ? width : 24) * (motion.restingOpen == true ? 0 : 1 - progress)))
                    .accessibilityHidden(!presentation.isOpen)
                    .accessibilityAction(.escape) { presentation.isOpen = false }

                content
                    .environment(presentation)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .accessibilityHidden(presentation.isOpen)
                    .overlay { dismissalSurface(coverage: progress) }
                    .animation(reduceMotion ? nil : .smooth(duration: 0.2)) { surface in
                        let shape = DrawerSurfaceShape(cornerRadius: progress > 0 ? 32 : 0, safeArea: geometry.safeAreaInsets)
                        surface.clipShape(shape)
                            .overlay {
                                if colorScheme == .dark {
                                    shape.stroke(Color.appHairline, lineWidth: 1 / displayScale)
                                        .opacity(progress)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                    }
                    .offset(x: pixelAligned(width * progress))
            }
            .gesture(DrawerPanGesture(
                canMove: { translation in translation * direction > 0 ? motion.restingOpen != true && motion.progress < 1 : motion.progress > 0 },
                onBegan: beginDragging,
                onChanged: { translation in motion.track(by: translation * direction / max(width, 1)) },
                onEnded: { velocity in endDragging(velocity: velocity * direction / max(width, 1)) },
                onCancelled: cancelDragging
            ))
            #if RC_PERF_HARNESS
            .background {
                PerformanceReplayDrawerPublisher(motion: motion, begin: beginDragging,
                    track: motion.track, end: endDragging, cancel: cancelDragging, reset: resetMotion)
            }
            #endif
        }
        .background { DrawerBackground() }
        .onChange(of: presentation.isOpen) { _, open in
            guard open != committedOpen else { return }
            HapticService.shared.cancelInteraction(owner: hapticOwner)
            committedOpen = open
            motion.move(open: open, animated: !reduceMotion)
        }
        .onChange(of: motion.restingOpen, initial: true) { _, resting in
            if let resting {
                presentation.rest(open: resting)
                if resting { HapticService.shared.prepareButtonPress() }
            }
        }
        .onDisappear {
            HapticService.shared.cancelInteraction(owner: hapticOwner)
        }
    }

    private func dismissalSurface(coverage: CGFloat) -> some View {
        Button {
            presentation.isOpen = false
        } label: {
            Rectangle()
                .fill(Color.black.opacity(0.12))
                .opacity(coverage)
                .contentShape(.rect)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: nil, pressedScale: 1, pressedOpacity: 1))
        .accessibilityLabel("Close conversations")
        .accessibilityIdentifier("close-conversations")
        .accessibilityHidden(!presentation.isOpen)
        .allowsHitTesting(presentation.isOpen)
        .ignoresSafeArea()
    }

    private var direction: CGFloat { layoutDirection == .rightToLeft ? -1 : 1 }

    private func pixelAligned(_ distance: CGFloat) -> CGFloat {
        (distance * displayScale).rounded() / displayScale
    }

    private func beginDragging(in view: UIView) {
        HapticService.shared.beginSelectionInteraction(owner: hapticOwner, in: view)
        dragInitiallyOpen = committedOpen
        motion.beginTracking()
        guard !committedOpen else { return }
        committedOpen = true
        presentation.isOpen = true
    }

    private func endDragging(velocity: CGFloat) {
        let progress = motion.progress
        guard let open = motion.release(velocity: velocity) else {
            HapticService.shared.cancelInteraction(owner: hapticOwner)
            return
        }
        if let event = DrawerDragHaptics.event(initialOpen: dragInitiallyOpen, open: open, progress: progress) {
            HapticService.shared.playInteraction(event, owner: hapticOwner)
        }
        HapticService.shared.finishInteraction(owner: hapticOwner)
        committedOpen = open
        presentation.isOpen = open
    }

    private func cancelDragging() {
        HapticService.shared.cancelInteraction(owner: hapticOwner)
        endDragging(velocity: 0)
    }

    #if RC_PERF_HARNESS
    private func resetMotion() {
        HapticService.shared.cancelInteraction(owner: hapticOwner)
        committedOpen = presentation.isOpen
        motion.move(open: presentation.isOpen, animated: false)
    }
    #endif
}

@MainActor
@Observable
final class DrawerMotion {
    private(set) var progress: CGFloat
    private(set) var restingOpen: Bool?

    @ObservationIgnored private var dragOrigin: CGFloat?
    @ObservationIgnored private var target: CGFloat
    @ObservationIgnored private var velocity: CGFloat = 0
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var frameTimestamp: CFTimeInterval?
    @ObservationIgnored private var movementSignpost: MotionSignpost?
    @ObservationIgnored private var swipe: DrawerSwipeTiming?
    @ObservationIgnored private var springInterval: OSSignpostIntervalState?

    private static let spring = Spring(duration: 0.2, bounce: 0)
    private static let closeSpring = Spring(duration: 0.145, bounce: 0)
    private static let pressSpring = Spring(duration: 0.095, bounce: 0)
    private static let pressedProgress: CGFloat = 0.965
    private static let releaseProjectionSeconds: CGFloat = 0.3

    #if RC_PERF_HARNESS
    var isAtRest: Bool { restingOpen != nil }
    #endif

    init(isOpen: Bool) {
        let resting: CGFloat = isOpen ? 1 : 0
        progress = resting
        target = resting
        restingOpen = isOpen
    }

    static func restsOpen(progress: CGFloat, velocity: CGFloat) -> Bool {
        progress + velocity * releaseProjectionSeconds > 0.5
    }

    var acceptsRowPress: Bool {
        restingOpen == true || (dragOrigin == nil && target == 1)
    }

    func pressRow() {
        guard restingOpen == true else { return }
        progress = min(progress, 0.985)
        animate(to: Self.pressedProgress, velocity: 0)
    }

    func releaseRow() {
        guard restingOpen == true, target == Self.pressedProgress else { return }
        animate(to: 1, velocity: 0)
    }

    func beginTracking() {
        stopSettling()
        if let restingOpen, let start = ResponsivenessMetrics.shared.mainLoopReading() {
            swipe = DrawerSwipeTiming(fromOpen: restingOpen, start: start)
        }
        movementSignpost = .drawerMovement(fromRestingOpen: restingOpen)
        restingOpen = nil
        dragOrigin = progress
    }

    func track(by translation: CGFloat) {
        guard let dragOrigin else { return }
        swipe?.sample()
        progress = min(max(dragOrigin + translation, 0), 1)
    }

    func release(velocity: CGFloat) -> Bool? {
        guard dragOrigin != nil else { return nil }
        swipe?.release()
        dragOrigin = nil
        let open = Self.restsOpen(progress: progress, velocity: velocity)
        settle(open: open, velocity: velocity)
        return open
    }

    func move(open: Bool, animated: Bool) {
        dragOrigin = nil
        if animated {
            if swipe != nil { endMovement(at: nil) }
            settle(open: open, velocity: displayLink == nil ? 0 : velocity)
        } else {
            stopSettling()
            progress = open ? 1 : 0
            target = progress
            restingOpen = open
        }
    }

    fileprivate func advance(_ link: CADisplayLink) {
        swipe?.sample()
        let elapsed = link.targetTimestamp - (frameTimestamp ?? link.timestamp)
        frameTimestamp = link.targetTimestamp
        var value = progress
        var nextVelocity = velocity
        let spring = restingOpen == true ? Self.pressSpring : (target == 0 ? Self.closeSpring : Self.spring)
        spring.update(value: &value, velocity: &nextVelocity, target: target, deltaTime: elapsed)
        let reachedTarget = (value - target) * (progress - target) <= 0
        let atRest = abs(value - target) < 0.001 && abs(nextVelocity) < 0.05
        if reachedTarget || atRest {
            stopSettling(at: target)
            progress = target
            if restingOpen == nil { restingOpen = target == 1 }
        } else {
            progress = value
            velocity = nextVelocity
        }
    }

    private func settle(open: Bool, velocity: CGFloat) {
        restingOpen = nil
        animate(to: open ? 1 : 0, velocity: velocity)
    }

    private func animate(to destination: CGFloat, velocity: CGFloat) {
        target = destination
        self.velocity = velocity
        guard progress != target else {
            stopSettling(at: target)
            if restingOpen == nil { restingOpen = target == 1 }
            return
        }
        if restingOpen == nil, springInterval == nil {
            if movementSignpost == nil { movementSignpost = .drawerMovement(fromRestingOpen: nil) }
            let signposter = AppPerformanceDiagnostics.pointsOfInterest
            springInterval = signposter.beginInterval("DrawerSpring", id: signposter.makeSignpostID())
        }
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: DrawerFrameTarget(motion: self), selector: #selector(DrawerFrameTarget.step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func endMovement(at destination: CGFloat?) {
        if let springInterval { AppPerformanceDiagnostics.pointsOfInterest.endInterval("DrawerSpring", springInterval) }
        springInterval = nil
        movementSignpost?.end()
        movementSignpost = nil
        swipe?.finish(at: destination)
        swipe = nil
    }

    private func stopSettling(at destination: CGFloat? = nil) {
        endMovement(at: destination)
        displayLink?.invalidate()
        displayLink = nil
        frameTimestamp = nil
        velocity = 0
    }
}

@MainActor
private struct DrawerSwipeTiming {
    private static let logger = AppLogger(category: "DrawerSwipe")
    private let fromOpen: Bool
    private var drag: DrawerSwipePhase?
    private var current: DrawerSwipePhase

    init(fromOpen: Bool, start: MainRunLoopBusyPeriods.Reading) {
        self.fromOpen = fromOpen
        current = DrawerSwipePhase(start: start)
    }

    mutating func sample() {
        if let now = ResponsivenessMetrics.shared.mainLoopReading() { current.record(now) }
    }

    mutating func release() {
        sample()
        drag = current
        current = DrawerSwipePhase(start: current.last)
    }

    func finish(at destination: CGFloat?) {
        let outcome = destination.map { $0 == 1 ? "open" : "closed" } ?? "interrupted"
        let tracking = (drag ?? current).fields("drag")
        let spring = drag == nil ? "" : " " + current.fields("spring")
        Self.logger.info("from=\(fromOpen ? "open" : "closed") end=\(outcome) \(tracking)\(spring)")
    }
}

struct DrawerSwipePhase {
    typealias Reading = MainRunLoopBusyPeriods.Reading
    private let start: Reading
    private(set) var last: Reading
    private var continuous = true
    private var updates = 0
    private var maxGap: UInt64 = 0
    private var busyInGap: UInt64 = 0
    private var maxBusy: UInt64 = 0
    private var maxBusyStart: UInt64 = 0

    init(start: Reading) {
        self.start = start
        last = start
    }

    mutating func record(_ now: Reading) {
        guard now.busyNs >= last.busyNs else {
            continuous = false
            last = now
            return
        }
        let gap = now.uptimeNs - last.uptimeNs
        let busy = now.busyNs - last.busyNs
        if gap > maxGap {
            maxGap = gap
            busyInGap = busy
        }
        if busy > maxBusy {
            maxBusy = busy
            maxBusyStart = last.uptimeNs - start.uptimeNs
        }
        updates += 1
        last = now
    }

    func fields(_ phase: String) -> String {
        guard continuous else { return "\(phase)=discontinuous" }
        return "\(phase)Us=\((last.uptimeNs - start.uptimeNs) / 1000) \(phase)Updates=\(updates)"
            + " \(phase)GapUs=\(maxGap / 1000) \(phase)BusyInGapUs=\(busyInGap / 1000)"
            + " \(phase)MaxBusyUs=\(maxBusy / 1000) \(phase)MaxBusyAtUs=\(maxBusyStart / 1000)"
    }
}

@MainActor
private final class DrawerFrameTarget: NSObject {
    private weak var motion: DrawerMotion?

    init(motion: DrawerMotion) {
        self.motion = motion
    }

    @objc func step(_ link: CADisplayLink) {
        guard let motion else {
            link.invalidate()
            return
        }
        motion.advance(link)
    }
}

private struct DrawerPanGesture: UIGestureRecognizerRepresentable {
    let canMove: (CGFloat) -> Bool
    let onBegan: (UIView) -> Void
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat) -> Void
    let onCancelled: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(converter: converter, canMove: canMove)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.canMove = canMove
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began:
            guard let view = recognizer.view else { return }
            onBegan(view)
            if let translation = context.converter.localTranslation { onChanged(translation.x) }
        case .changed:
            if let translation = context.converter.localTranslation { onChanged(translation.x) }
        case .ended:
            HapticService.shared.signposter.emitEvent("drawer-gesture-end")
            onEnded(context.converter.localVelocity?.x ?? 0)
        case .cancelled:
            onCancelled()
        default:
            break
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private let converter: CoordinateSpaceConverter
        var canMove: (CGFloat) -> Bool

        init(converter: CoordinateSpaceConverter, canMove: @escaping (CGFloat) -> Bool) {
            self.converter = converter
            self.canMove = canMove
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let translation = converter.localTranslation, abs(translation.x) > abs(translation.y) else { return false }
            return canMove(translation.x)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            Self.scrollAxis(of: other) == .horizontal
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            Self.scrollAxis(of: other) == .vertical
        }

        private static func scrollAxis(of recognizer: UIGestureRecognizer) -> Axis? {
            guard let scrollView = recognizer.view as? UIScrollView, recognizer === scrollView.panGestureRecognizer else { return nil }
            let insets = scrollView.adjustedContentInset
            let overflowsHorizontally = scrollView.contentSize.width + insets.left + insets.right > scrollView.bounds.width
            return scrollView.alwaysBounceHorizontal || overflowsHorizontally ? .horizontal : .vertical
        }
    }
}

private struct DrawerSurfaceShape: Shape {
    var cornerRadius: CGFloat
    let safeArea: EdgeInsets

    var animatableData: CGFloat {
        get { cornerRadius }
        set { cornerRadius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let bounds = CGRect(
            x: rect.minX,
            y: rect.minY - safeArea.top,
            width: rect.width,
            height: rect.height + safeArea.top + safeArea.bottom
        )
        return Path(roundedRect: bounds, cornerRadius: cornerRadius, style: .continuous)
    }
}
