import CoreGraphics
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

@MainActor
struct ConversationDrawerMotionTests {
    @Test(arguments: [
        (0.45, 0, false), (0.55, 0, true), (0.1, 1, false),
        (0.2, 5, true), (0.8, -5, false), (0.12, 1.5, true), (0.88, -1.5, false),
    ] as [(CGFloat, CGFloat, Bool)])
    func aReleaseRestsOnTheSideItsVelocityCarriesItTo(progress: CGFloat, velocity: CGFloat, restsOpen: Bool) {
        #expect(DrawerMotion.restsOpen(progress: progress, velocity: velocity) == restsOpen)
    }

    @Test func earlyPressCanAcknowledgeWithoutInterruptingTheOpeningSpring() {
        let surface = SurfaceStub()
        let motion = surface.motion(isOpen: false)
        #expect(!motion.acceptsRowPress)
        motion.beginTracking()
        motion.track(by: 0.8)
        #expect(!motion.acceptsRowPress)
        #expect(motion.release(velocity: 0) == true)
        #expect(motion.acceptsRowPress)
        motion.pressRow()
        motion.releaseRow()
        #expect(surface.slides.count == 1)
        #expect(motion.restingOpen == nil)
        motion.move(open: false, animated: true)
        #expect(!motion.acceptsRowPress)
    }

    @Test func cancellingAPressCannotReopenAClosingDrawer() {
        let surface = SurfaceStub()
        let motion = surface.motion(isOpen: true)
        motion.pressRow()
        #expect(motion.progress < 1)
        #expect(motion.restingOpen == true)
        motion.move(open: false, animated: true)
        motion.releaseRow()
        #expect(surface.slides.last?.to == 0)
        surface.finish(1)
        #expect(motion.restingOpen == false)
    }

    @Test func grabbingASlideContinuesFromWhereItIsDrawn() {
        let surface = SurfaceStub()
        let motion = surface.motion(isOpen: false)
        motion.move(open: true, animated: true)
        surface.slideElapsed = 0.06
        let drawn = motion.progress
        #expect(drawn > 0.1 && drawn < 0.9)
        motion.beginTracking()
        #expect(surface.placed.last == drawn)
        motion.track(by: 0.05)
        #expect(motion.progress == drawn + 0.05)
        surface.finish(0)
        #expect(motion.restingOpen == nil)
        #expect(surface.placed.last == drawn + 0.05)
    }

    @Test func reversingASlideKeepsItsPositionAndSpeed() throws {
        let surface = SurfaceStub()
        let motion = surface.motion(isOpen: false)
        motion.move(open: true, animated: true)
        surface.slideElapsed = 0.06
        let drawn = motion.progress
        motion.move(open: false, animated: true)
        let reversed = try #require(surface.slides.last)
        #expect(reversed.from == drawn)
        #expect(reversed.velocity > 0)
        var rested: [Bool] = []
        motion.onRest = { rested.append($0) }
        surface.finish(0)
        #expect(rested.isEmpty)
        surface.finish(1)
        #expect(rested == [false])
    }

    @Test(arguments: [(false, 8), (true, -8)] as [(Bool, CGFloat)])
    func aHardFlickNeverCarriesTheCardPastItsEdge(startsOpen: Bool, velocity: CGFloat) throws {
        let surface = SurfaceStub()
        let motion = surface.motion(isOpen: startsOpen)
        motion.beginTracking()
        motion.track(by: startsOpen ? -0.6 : 0.6)
        #expect(motion.release(velocity: velocity) == !startsOpen)
        let slide = try #require(surface.slides.last)
        let positions = stride(from: 0, through: slide.duration, by: 1.0 / 240).map { slide.progress(after: $0) }
        #expect(positions.allSatisfy { $0 > -0.001 && $0 < 1.001 })
        #expect(slide.progress(after: slide.duration) == slide.to)
    }

    @Test func aProgrammaticRequestEndsTheDragItInterrupts() {
        let surface = SurfaceStub()
        let motion = surface.motion(isOpen: false)
        motion.beginTracking()
        motion.track(by: 0.3)
        motion.move(open: false, animated: false)
        motion.track(by: 0.6)
        #expect(motion.progress == 0)
        #expect(surface.placed.last == 0)
        #expect(motion.release(velocity: 10) == nil)
    }

    @Test func trackingStaysWithinTheDrawerRange() {
        let motion = DrawerMotion(isOpen: true)
        motion.beginTracking()
        motion.track(by: 2)
        #expect(motion.progress == 1)
        motion.track(by: -3)
        #expect(motion.progress == 0)
    }

    @Test func aDragReleasedAtTheClosedEdgeSettlesClosed() {
        let presentation = DrawerPresentation(isOpen: true)
        let motion = DrawerMotion(isOpen: true)
        let drawer = DrawerViewController(presentation: presentation, motion: motion, content: UIViewController(), sidebar: UIHostingController(rootView: EmptyView()))
        motion.beginTracking()
        motion.track(by: -1)
        #expect(motion.release(velocity: 0) == false)
        presentation.isOpen = false
        #expect(presentation.isSettledClosed)
        withExtendedLifetime(drawer) {}
    }

    @Test func aDragLeavesTheClosedRestAtOnceAndReturnsToItWithoutOpening() {
        let presentation = DrawerPresentation(isOpen: false)
        let drawer = DrawerViewController(presentation: presentation, motion: DrawerMotion(isOpen: false), content: UIViewController(), sidebar: UIHostingController(rootView: EmptyView()))
        let finger = FingerStub()
        for (state, x) in [(UIGestureRecognizer.State.began, 0.5), (.changed, 0)] {
            finger.move(to: x, state)
            drawer.panned(finger)
            #expect(!presentation.isSettledClosed && !presentation.isOpen)
        }
        finger.move(to: 0, .ended)
        drawer.panned(finger)
        #expect(presentation.isSettledClosed && !presentation.isOpen)
    }

    @Test func aDragMovesThePanelsAndTheirViewsLearnWhereTheyRest() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let chat = PlaceRecorder(), history = PlaceRecorder()
        let motion = DrawerMotion(isOpen: false)
        let drawer = DrawerViewController(
            presentation: DrawerPresentation(isOpen: false), motion: motion, content: UIHostingController(rootView: chat.view),
            sidebar: UIHostingController(rootView: history.view))
        window.rootViewController = drawer
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let closed = [chat.x, history.x]
        #expect(closed[0] == 0)

        motion.beginTracking()
        for step in 1...5 {
            motion.track(by: CGFloat(step) / 10)
            window.layoutIfNeeded()
        }
        let card = try #require(drawer.children.last?.view)
        #expect(card.convert(CGPoint.zero, to: window).x > 100)
        #expect([chat.x, history.x] == closed)

        motion.move(open: true, animated: false)
        window.layoutIfNeeded()
        #expect(chat.x == card.convert(CGPoint.zero, to: window).x)
        #expect(history.x == 0)

        motion.move(open: false, animated: false)
        window.layoutIfNeeded()
        #expect([chat.x, history.x] == closed)
    }

    @Test func pressingARowThatIsStillPressedHoldsItStill() throws {
        let surface = SurfaceStub()
        let motion = surface.motion(isOpen: true)
        motion.pressRow()
        surface.slideElapsed = .infinity
        motion.releaseRow()
        motion.pressRow()
        let held = try #require(surface.slides.last)
        #expect(held.from == held.to)
        #expect(held.relativeVelocity == 0)
        #expect(held.duration.isFinite)
    }
}

private final class FingerStub: UIPanGestureRecognizer {
    private var x: CGFloat = 0
    private var phase = State.possible

    override var state: State {
        get { phase }
        set {}
    }

    func move(to x: CGFloat, _ phase: State) {
        self.x = x
        self.phase = phase
    }

    override func translation(in view: UIView?) -> CGPoint { CGPoint(x: x, y: 0) }
    override func velocity(in view: UIView?) -> CGPoint { .zero }
}

@MainActor
private final class PlaceRecorder {
    private(set) var x: CGFloat?

    var view: some View {
        Color.clear.ignoresSafeArea().onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).minX }) { [weak self] in self?.x = $0 }
    }
}

@MainActor
private final class SurfaceStub: DrawerSurface {
    var slideElapsed: TimeInterval = 0
    private(set) var placed: [CGFloat] = []
    private(set) var slides: [DrawerSlide] = []
    private var completions: [@MainActor () -> Void] = []

    func motion(isOpen: Bool) -> DrawerMotion {
        let motion = DrawerMotion(isOpen: isOpen)
        motion.surface = self
        return motion
    }

    func place(at progress: CGFloat) { placed.append(progress) }

    func slide(_ slide: DrawerSlide, completion: @escaping @MainActor () -> Void) {
        slideElapsed = 0
        slides.append(slide)
        completions.append(completion)
    }

    func finish(_ index: Int) { completions[index]() }
}
