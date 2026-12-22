import Observation

@MainActor
protocol DrawerContainer: AnyObject {
    var headsOpen: Bool { get }
    func slide(open: Bool)
    func setOpen(_ open: Bool)
    func handOffMotion()
}

@MainActor
struct HistoryCover {
    let drawer: DrawerPresentation
    let isPersistent: Bool

    var showsHistory: Bool { isPersistent ? drawer.isOpen : drawer.isSettledOpen }
    var hidesChat: Bool { !isPersistent && drawer.isSettledOpen }
}

@MainActor
@Observable
final class DrawerPresentation {
    var isOpen: Bool {
        didSet {
            guard isOpen != oldValue else { return }
            settle(resting: nil)
            container?.setOpen(isOpen)
        }
    }
    private(set) var isSettledOpen: Bool
    private(set) var isSettledClosed: Bool
    @ObservationIgnored weak var container: (any DrawerContainer)?

    init(isOpen: Bool) {
        self.isOpen = isOpen
        isSettledOpen = isOpen
        isSettledClosed = !isOpen
    }

    func move(open: Bool) {
        guard let container else {
            isOpen = open
            return
        }
        container.slide(open: open)
        Task { [weak self] in
            guard let self else { return }
            self.container?.handOffMotion()
            isOpen = self.container?.headsOpen ?? open
        }
    }

    func leaveClosed() { isSettledClosed = false }

    func rest(open: Bool) {
        settle(resting: open == isOpen ? open : nil)
    }

    private func settle(resting: Bool?) {
        isSettledOpen = resting == true
        isSettledClosed = resting == false
    }
}
