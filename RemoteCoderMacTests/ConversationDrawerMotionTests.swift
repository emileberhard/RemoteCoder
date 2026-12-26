import Observation
import Synchronization
import Testing
@testable import RemoteCoder

@MainActor
struct ConversationDrawerMotionTests {
    @Test func narrowWindowKeepsTheLastOpenedPanelAndRestoresOnlyDisplacedPanels() {
        var fit = ChatColumnFit()
        let drawer = DrawerPresentation(isOpen: true)
        let history = HistoryCover(drawer: drawer, isPersistent: true)
        fit.update(.capacity(ChatColumnFit.fits(width: 860)), drawer: drawer, inspectorRequested: true)
        #expect(!history.showsHistory)
        #expect(fit.showsInspector(requested: true, sidebarOpen: drawer.isOpen))

        fit.update(.inspector, drawer: drawer, inspectorRequested: false)
        #expect(history.showsHistory)
        fit.update(.inspector, drawer: drawer, inspectorRequested: true)
        #expect(!history.showsHistory)
        fit.update(.sidebar(true), drawer: drawer, inspectorRequested: true)
        #expect(history.showsHistory)
        #expect(!fit.showsInspector(requested: true, sidebarOpen: drawer.isOpen))

        fit.update(.capacity(ChatColumnFit.fits(width: 862)), drawer: drawer, inspectorRequested: true)
        #expect(history.showsHistory)
        #expect(fit.showsInspector(requested: true, sidebarOpen: drawer.isOpen))

        fit.update(.capacity(false), drawer: drawer, inspectorRequested: true)
        #expect(history.showsHistory)
        fit.update(.inspector, drawer: drawer, inspectorRequested: true)
        #expect(!history.showsHistory)
        fit.update(.capacity(true), drawer: drawer, inspectorRequested: true)
        #expect(history.showsHistory)

        fit.update(.sidebar(false), drawer: drawer, inspectorRequested: true)
        fit.update(.capacity(false), drawer: drawer, inspectorRequested: true)
        fit.update(.inspector, drawer: drawer, inspectorRequested: false)
        fit.update(.capacity(true), drawer: drawer, inspectorRequested: false)
        #expect(!history.showsHistory)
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

    @Test func aRequestedMoveSlidesBeforeTheOpenStateChanges() async {
        let presentation = DrawerPresentation(isOpen: false)
        let container = ContainerStub(presentation: presentation)
        presentation.move(open: true)
        #expect(container.events == ["slide open=true whileOpen=false"])
        await container.handedOff(1)
        #expect(container.events == ["slide open=true whileOpen=false", "hand off", "set open=true"])
        #expect(presentation.isOpen)
    }

    @Test func aMoveReversedBeforeItsStateChangesKeepsTheLastDirection() async {
        let presentation = DrawerPresentation(isOpen: true)
        let container = ContainerStub(presentation: presentation)
        presentation.move(open: false)
        presentation.move(open: true)
        await container.handedOff(2)
        #expect(container.events.count(where: { $0 == "hand off" }) == 2)
        #expect(presentation.isOpen)
        #expect(!container.events.contains { $0.hasPrefix("set") })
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

@MainActor
private final class ContainerStub: DrawerContainer {
    private(set) var headsOpen: Bool
    private(set) var events: [String] = []
    private let presentation: DrawerPresentation
    private var pendingHandOffs = 0
    private var waiter: CheckedContinuation<Void, Never>?

    init(presentation: DrawerPresentation) {
        self.presentation = presentation
        headsOpen = presentation.isOpen
        presentation.container = self
    }

    func slide(open: Bool) {
        headsOpen = open
        events.append("slide open=\(open) whileOpen=\(presentation.isOpen)")
    }

    func setOpen(_ open: Bool) {
        events.append("set open=\(open)")
    }

    func handOffMotion() {
        events.append("hand off")
        pendingHandOffs -= 1
        guard pendingHandOffs == 0 else { return }
        waiter?.resume()
        waiter = nil
    }

    func handedOff(_ count: Int) async {
        pendingHandOffs = count
        await withCheckedContinuation { waiter = $0 }
    }
}
