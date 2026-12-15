import Foundation
import Observation
import OSLog

enum ExternalEvent: Equatable, Sendable {
    case quickAction(RemoteCoderQuickActionRequest)
    case presentVoiceCall(UUID)
    case openConversation(ConversationAddress, opening: ConversationSearchOpening? = nil, draft: String? = nil)
    case newConversation(hostID: UUID, workingDirectory: String, draft: String?)
    case sharedItems(UUID)
    case completionNotificationTap(payloadJSON: String)

    var conversationHostID: UUID? {
        switch self {
        case .openConversation(let address, _, _): address.hostID
        case .newConversation(let hostID, _, _): hostID
        default: nil
        }
    }

    var expires: Bool {
        if case .completionNotificationTap = self { return false }
        return true
    }
}

@MainActor
@Observable
final class ExternalEventRouter {
    private struct Pending {
        let event: ExternalEvent
        let receivedAt: Date
    }

    static let maximumAge: TimeInterval = 60

    @ObservationIgnored private var mainScreen: (id: UUID, perform: @MainActor (ExternalEvent) -> Void)?
    @ObservationIgnored private var activeMainScreenID: UUID?
    private(set) var keyScreenID: UUID?
    @ObservationIgnored private var pending: Pending?
    @ObservationIgnored private var isNavigationReady = false
    @ObservationIgnored private var mainWindowOpener: (@MainActor () -> Void)?
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let logger = AppLogger(category: "ExternalEvents")

    init(now: @escaping @MainActor () -> Date) {
        self.now = now
    }

    func attach(openMainWindow: @escaping @MainActor () -> Void) {
        mainWindowOpener = openMainWindow
    }

    var hasPendingCompletionTap: Bool {
        if case .completionNotificationTap = pending?.event { return true }
        return false
    }

    func setNavigationReady() {
        isNavigationReady = true
        deliverPending()
    }

    func register(id: UUID, perform: @escaping @MainActor (ExternalEvent) -> Void) {
        mainScreen = (id, perform)
        deliverPending()
    }

    func unregister(id: UUID) {
        if mainScreen?.id == id { mainScreen = nil }
        if activeMainScreenID == id { activeMainScreenID = nil }
        if keyScreenID == id { keyScreenID = activeMainScreenID }
    }

    func setActive(_ isActive: Bool, screen id: UUID) {
        if isActive {
            activeMainScreenID = id
            keyScreenID = id
            deliverPending()
        } else {
            if activeMainScreenID == id { activeMainScreenID = nil }
            if keyScreenID == id { keyScreenID = activeMainScreenID }
        }
    }

    func setOpen(screen id: UUID) {
        activeMainScreenID = id
        if keyScreenID == nil { keyScreenID = id }
        deliverPending()
    }

    func setKey(screen id: UUID) {
        if mainScreen?.id == id { activeMainScreenID = id }
        keyScreenID = id
        deliverPending()
    }

    func receive(_ event: ExternalEvent) {
        if case .quickAction(let request) = event, request.action == .voiceChat {
            VoiceModeDiagnostics.log("voice request received fresh=\(request.startsFreshVoiceChat)")
        }
        if case .presentVoiceCall(let callID) = event {
            VoiceModeDiagnostics.log("voice call presentation received call=\(callID)")
        }
        pending = Pending(event: event, receivedAt: now())
        deliverPending()
    }

    func summon(_ event: ExternalEvent) {
        receive(event)
        if let mainWindowOpener {
            mainWindowOpener()
        } else if mainScreen == nil {
            logger.error("No window has attached a window opener; the main window cannot open.")
        }
    }

    @discardableResult
    func openMainWindow() -> Bool {
        guard let mainWindowOpener else {
            logger.error("No window has attached a window opener; the main window cannot open.")
            return false
        }
        mainWindowOpener()
        return true
    }

    private func deliverPending() {
        guard let held = pending else { return }
        guard !held.event.expires || now().timeIntervalSince(held.receivedAt) <= Self.maximumAge else {
            pending = nil
            logger.notice("Dropped expired external event.")
            return
        }
        if case .completionNotificationTap = held.event, !isNavigationReady { return }
        guard let mainScreen, activeMainScreenID == mainScreen.id else { return }
        pending = nil
        mainScreen.perform(held.event)
    }
}

extension ExternalEvent {
    init?(url: URL) {
        if let link = RemoteCoderDeepLinks.conversation(from: url) {
            switch link.destination {
            case .thread(let id, let itemKey):
                self = .openConversation(.init(hostID: link.hostID, threadID: id),
                                         opening: itemKey.map { .init(itemKey: $0, findTerm: nil) }, draft: link.draft)
            case .newChat(let directory):
                self = .newConversation(hostID: link.hostID, workingDirectory: directory, draft: link.draft)
            }
        } else if let request = RemoteCoderDeepLinks.request(from: url) {
            self = .quickAction(request)
        } else if let id = RemoteCoderDeepLinks.sharedItems(from: url) {
            self = .sharedItems(id)
        } else if let id = RemoteCoderDeepLinks.voiceCall(from: url) {
            self = .presentVoiceCall(id)
        } else {
            return nil
        }
    }
}
