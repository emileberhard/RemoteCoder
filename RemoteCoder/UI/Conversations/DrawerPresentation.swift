import Observation

@MainActor
protocol DrawerContainer: AnyObject {
    func setOpen(_ open: Bool)
    func handOffMotion()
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

    func rest(open: Bool) {
        settle(resting: open == isOpen ? open : nil)
    }

    func handOffMotion() { container?.handOffMotion() }

    private func settle(resting: Bool?) {
        isSettledOpen = resting == true
        isSettledClosed = resting == false
    }
}
