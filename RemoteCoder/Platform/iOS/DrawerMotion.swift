import Foundation
import SwiftUI
import os

extension EnvironmentValues {
    @Entry var drawerMotion: DrawerMotion?
}

@MainActor
protocol DrawerSurface: AnyObject {
    var slideElapsed: TimeInterval { get }
    func place(at progress: CGFloat)
    func slide(_ slide: DrawerSlide, completion: @escaping @MainActor () -> Void)
}

struct DrawerSlide {
    private static let restingDistance = 0.001
    let id = UUID()
    let spring: Spring
    let from: CGFloat
    let to: CGFloat
    let velocity: CGFloat
    let duration: TimeInterval

    init(spring: Spring, from: CGFloat, to: CGFloat, velocity: CGFloat) {
        self.spring = spring
        self.from = from
        self.to = to
        let fastestWithoutOvershoot = (spring.stiffness / spring.mass).squareRoot() * abs(to - from)
        let velocity = min(max(velocity, -fastestWithoutOvershoot), fastestWithoutOvershoot)
        self.velocity = velocity
        duration = spring.settlingDuration(fromValue: from, toValue: to, initialVelocity: velocity, epsilon: Self.restingDistance)
    }

    var relativeVelocity: CGFloat { from == to ? 0 : velocity / (to - from) }

    func progress(after elapsed: TimeInterval) -> CGFloat {
        elapsed < duration ? spring.value(fromValue: from, toValue: to, initialVelocity: velocity, time: elapsed) : to
    }

    func velocity(after elapsed: TimeInterval) -> CGFloat {
        elapsed < duration ? spring.velocity(fromValue: from, toValue: to, initialVelocity: velocity, time: elapsed) : 0
    }
}

@MainActor
final class DrawerMotion {
    private enum Phase {
        case resting(open: Bool)
        case pressing(DrawerSlide)
        case dragging(from: CGFloat, at: CGFloat)
        case settling(DrawerSlide)
    }

    private static let openSpring = Spring(duration: 0.2, bounce: 0)
    static let closingDuration: TimeInterval = 0.145
    private static let closeSpring = Spring(duration: closingDuration, bounce: 0)
    private static let pressSpring = Spring(duration: 0.095, bounce: 0)
    private static let pressedProgress: CGFloat = 0.965
    private static let firstPressedProgress: CGFloat = 0.985
    private static let releaseProjectionSeconds: CGFloat = 0.3

    weak var surface: (any DrawerSurface)?
    var onRest: ((Bool) -> Void)?
    private var phase: Phase
    private var movementSignpost: MotionSignpost?
    private var springInterval: OSSignpostIntervalState?
    private var swipe: DrawerSwipeTiming?

    init(isOpen: Bool) {
        phase = .resting(open: isOpen)
    }

    static func restsOpen(progress: CGFloat, velocity: CGFloat) -> Bool {
        progress + velocity * releaseProjectionSeconds > 0.5
    }

    var progress: CGFloat {
        switch phase {
        case .resting(let open): open ? 1 : 0
        case .dragging(_, let progress): progress
        case .pressing(let slide), .settling(let slide): slide.progress(after: surface?.slideElapsed ?? 0)
        }
    }

    var restingOpen: Bool? {
        switch phase {
        case .resting(let open): open
        case .pressing: true
        case .dragging, .settling: nil
        }
    }

    var headsOpen: Bool {
        switch phase {
        case .resting(let open): open
        case .pressing, .dragging: true
        case .settling(let slide): slide.to == 1
        }
    }

    var acceptsRowPress: Bool {
        if case .dragging = phase { false } else { headsOpen }
    }

    func pressRow() {
        guard restingOpen == true else { return }
        press(from: min(progress, Self.firstPressedProgress), to: Self.pressedProgress)
    }

    func releaseRow() {
        guard case .pressing(let slide) = phase, slide.to == Self.pressedProgress else { return }
        press(from: progress, to: 1)
    }

    func beginTracking() {
        let origin = progress
        let restingOpen = restingOpen
        endMovement(at: nil)
        swipe = restingOpen.flatMap { open in
            ResponsivenessMetrics.shared.mainLoopReading().map { DrawerSwipeTiming(fromOpen: open, start: $0) }
        }
        movementSignpost = .drawerMovement(fromRestingOpen: restingOpen)
        phase = .dragging(from: origin, at: origin)
        surface?.place(at: origin)
    }

    func track(by translation: CGFloat) {
        guard case .dragging(let origin, _) = phase else { return }
        swipe?.sample()
        let progress = min(max(origin + translation, 0), 1)
        phase = .dragging(from: origin, at: progress)
        surface?.place(at: progress)
    }

    func release(velocity: CGFloat) -> Bool? {
        guard case .dragging(_, let progress) = phase else { return nil }
        swipe?.sample()
        let open = Self.restsOpen(progress: progress, velocity: velocity)
        settle(open: open, from: progress, velocity: velocity)
        return open
    }

    func move(open: Bool, animated: Bool) {
        let progress = progress
        let velocity: CGFloat = switch phase {
        case .pressing(let slide), .settling(let slide): slide.velocity(after: surface?.slideElapsed ?? 0)
        case .resting, .dragging: 0
        }
        if swipe != nil { endMovement(at: nil) }
        if animated {
            settle(open: open, from: progress, velocity: velocity)
        } else {
            rest(open: open)
        }
    }

    private func settle(open: Bool, from origin: CGFloat, velocity: CGFloat) {
        let destination: CGFloat = open ? 1 : 0
        guard origin != destination else { return rest(open: open) }
        if springInterval == nil {
            if movementSignpost == nil { movementSignpost = .drawerMovement(fromRestingOpen: nil) }
            let signposter = AppPerformanceDiagnostics.pointsOfInterest
            springInterval = signposter.beginInterval("DrawerSpring", id: signposter.makeSignpostID())
        }
        let slide = DrawerSlide(spring: open ? Self.openSpring : Self.closeSpring, from: origin, to: destination, velocity: velocity)
        phase = .settling(slide)
        run(slide)
    }

    private func press(from origin: CGFloat, to destination: CGFloat) {
        let slide = DrawerSlide(spring: Self.pressSpring, from: origin, to: destination, velocity: 0)
        phase = .pressing(slide)
        run(slide)
    }

    private func run(_ slide: DrawerSlide) {
        surface?.slide(slide) { [weak self] in self?.finished(slide) }
    }

    private func finished(_ finished: DrawerSlide) {
        switch phase {
        case .settling(let slide) where slide.id == finished.id: rest(open: slide.to == 1)
        case .pressing(let slide) where slide.id == finished.id && slide.to == 1: phase = .resting(open: true)
        default: break
        }
    }

    private func rest(open: Bool) {
        phase = .resting(open: open)
        endMovement(at: open)
        surface?.place(at: open ? 1 : 0)
        onRest?(open)
    }

    private func endMovement(at open: Bool?) {
        if let springInterval { AppPerformanceDiagnostics.pointsOfInterest.endInterval("DrawerSpring", springInterval) }
        springInterval = nil
        movementSignpost?.end()
        movementSignpost = nil
        swipe?.finish(at: open)
        swipe = nil
    }
}

@MainActor
private struct DrawerSwipeTiming {
    private static let logger = AppLogger(category: "DrawerSwipe")
    private let fromOpen: Bool
    private var drag: DrawerDragTiming

    init(fromOpen: Bool, start: MainRunLoopBusyPeriods.Reading) {
        self.fromOpen = fromOpen
        drag = DrawerDragTiming(start: start)
    }

    mutating func sample() {
        if let now = ResponsivenessMetrics.shared.mainLoopReading() { drag.record(now) }
    }

    func finish(at open: Bool?) {
        let outcome = open.map { $0 ? "open" : "closed" } ?? "interrupted"
        Self.logger.info("from=\(fromOpen ? "open" : "closed") end=\(outcome) \(drag.fields)")
        #if RC_PERF_HARNESS
        PerfHarness.shared.drawerFollowedFinger(longestGap: drag.maxGap)
        #endif
    }
}

struct DrawerDragTiming {
    typealias Reading = MainRunLoopBusyPeriods.Reading
    private let start: Reading
    private var last: Reading
    private var continuous = true
    private var updates = 0
    private(set) var maxGap: UInt64 = 0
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

    var fields: String {
        guard continuous else { return "drag=discontinuous" }
        return "dragUs=\((last.uptimeNs - start.uptimeNs) / 1000) dragUpdates=\(updates)"
            + " dragGapUs=\(maxGap / 1000) dragBusyInGapUs=\(busyInGap / 1000)"
            + " dragMaxBusyUs=\(maxBusy / 1000) dragMaxBusyAtUs=\(maxBusyStart / 1000)"
    }
}
