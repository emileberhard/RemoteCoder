import CoreGraphics
import Observation
import Synchronization
import Testing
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

    @Test func aPauseBetweenDragUpdatesDoesNotHideABusierShorterGap() {
        var phase = DrawerSwipePhase(start: .init(uptimeNs: 10_000_000, busyNs: 5_000_000))
        phase.record(.init(uptimeNs: 90_000_000, busyNs: 6_000_000))
        phase.record(.init(uptimeNs: 112_000_000, busyNs: 26_000_000))
        #expect(phase.fields("drag") == "dragUs=102000 dragUpdates=2 dragGapUs=80000 dragBusyInGapUs=1000 dragMaxBusyUs=20000 dragMaxBusyAtUs=80000")
        var spring = DrawerSwipePhase(start: phase.last)
        spring.record(.init(uptimeNs: 123_000_000, busyNs: 29_000_000))
        #expect(spring.fields("spring") == "springUs=11000 springUpdates=1 springGapUs=11000 springBusyInGapUs=3000 springMaxBusyUs=3000 springMaxBusyAtUs=0")
    }

    @Test func replacingAnUnfinishedRunLoopPeriodInvalidatesOnlyThatPhase() {
        var phase = DrawerSwipePhase(start: .init(uptimeNs: 10_000_000, busyNs: 5_000_000))
        phase.record(.init(uptimeNs: 11_000_000, busyNs: 4_000_000))
        #expect(phase.fields("drag") == "drag=discontinuous")
    }

    @Test func earlyPressCanAcknowledgeWithoutInterruptingTheOpeningSpring() {
        let motion = DrawerMotion(isOpen: false)
        #expect(!motion.acceptsRowPress)
        motion.beginTracking()
        motion.track(by: 0.8)
        #expect(!motion.acceptsRowPress)
        #expect(motion.release(velocity: 0) == true)
        #expect(motion.acceptsRowPress)
        motion.pressRow()
        motion.releaseRow()
        #expect(motion.progress == 0.8)
        #expect(motion.restingOpen == nil)
        motion.move(open: false, animated: true)
        #expect(!motion.acceptsRowPress)
        motion.move(open: false, animated: false)
    }

    @Test func cancellingAPressCannotReopenAClosingDrawer() {
        let motion = DrawerMotion(isOpen: true)
        motion.pressRow()
        #expect(motion.progress < 1)
        #expect(motion.restingOpen == true)
        motion.move(open: false, animated: true)
        motion.releaseRow()
        #expect(!motion.acceptsRowPress)
        motion.move(open: false, animated: false)
        #expect(motion.restingOpen == false)
    }

    @Test func grabbingDuringASettleContinuesFromTheCurrentPosition() {
        let motion = DrawerMotion(isOpen: false)
        motion.move(open: true, animated: true)
        motion.beginTracking()
        motion.track(by: 0.25)
        #expect(motion.progress == 0.25)
        #expect(motion.release(velocity: 0) == false)
    }

    @Test func aProgrammaticRequestEndsTheDragItInterrupts() {
        let motion = DrawerMotion(isOpen: false)
        motion.beginTracking()
        motion.track(by: 0.3)
        motion.move(open: false, animated: false)
        motion.track(by: 0.6)
        #expect(motion.progress == 0)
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

    @Test func onlyARestOnTheRequestedSideSettlesThePresentation() {
        let presentation = DrawerPresentation(isOpen: false)
        #expect(presentation.isSettledClosed && !presentation.isSettledOpen)
        presentation.isOpen = true
        #expect(!presentation.isSettledClosed && !presentation.isSettledOpen)
        presentation.rest(open: false)
        #expect(!presentation.isSettledClosed && !presentation.isSettledOpen)
        presentation.rest(open: true)
        #expect(presentation.isSettledOpen && !presentation.isSettledClosed)
        presentation.isOpen = false
        #expect(!presentation.isSettledOpen && !presentation.isSettledClosed)
    }

    @Test func openingFromRestDoesNotNotifyReadersOfTheSettledOpenState() {
        let presentation = DrawerPresentation(isOpen: false)
        let notified = Mutex(false)
        withObservationTracking { _ = presentation.isSettledOpen } onChange: { notified.withLock { $0 = true } }
        presentation.isOpen = true
        presentation.rest(open: false)
        #expect(!notified.withLock { $0 })
    }
}
