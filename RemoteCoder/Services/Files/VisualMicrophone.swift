import AVFoundation
import Foundation
import Observation
import WebKit

@Observable
@MainActor
final class VisualMicrophone {
    enum Choice: String { case ask, allow, deny }

    private static let key = "visuals.microphone"
    private let defaults: UserDefaults
    private let available: @MainActor () -> Bool
    @ObservationIgnored private var prompt: Task<Void, Never>?
    @ObservationIgnored private var approved: [UUID: HTMLVisualInstance] = [:]
    private(set) var choice: Choice

    init(defaults: UserDefaults, available: @escaping @MainActor () -> Bool) {
        self.defaults = defaults
        self.available = available
        choice = defaults.string(forKey: Self.key).flatMap(Choice.init(rawValue:)) ?? .ask
    }

    static var systemAllowsRequest: Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized, .notDetermined: true
        default: false
        }
    }

    func setChoice(_ value: Choice) {
        guard choice != value else { return }
        prompt?.cancel()
        prompt = nil
        defaults.set(value.rawValue, forKey: Self.key)
        choice = value
        if value != .allow {
            for instance in approved.values { instance.microphoneRevision += 1 }
        }
    }

    func request(for instance: HTMLVisualInstance, id: UUID) async -> Bool {
        guard !instance.preparing, let dialogs = instance.dialogs, available(), choice != .deny else { return false }
        if waitingForPresentation(instance, id: id) {
            for await waiting in Observations({ @MainActor [self] in waitingForPresentation(instance, id: id) }) {
                if !waiting { break }
            }
        }
        guard !Task.isCancelled, eligible(instance, id: id) else { return false }
        if let prompt { await prompt.value }
        if choice == .ask {
            guard !Task.isCancelled, eligible(instance, id: id) else { return false }
            if prompt == nil {
                prompt = Task {
                    guard !Task.isCancelled else { return }
                    let answer = eligible(instance, id: id) ? await dialogs.askForVisualMicrophone() : nil
                    guard !Task.isCancelled else { return }
                    prompt = nil
                    guard let answer, eligible(instance, id: id) else { return }
                    setChoice(answer ? .allow : .deny)
                }
            }
            await prompt?.value
        }
        guard !Task.isCancelled, choice == .allow, eligible(instance, id: id) else { return false }
        approved[id] = instance
        return true
    }

    private func waitingForPresentation(_ instance: HTMLVisualInstance, id: UUID) -> Bool {
        instance.requestID == id && instance.page != nil && (instance.status == .loading
            || (instance.status == .live && instance.microphonePresentation == .pending))
    }

    private func eligible(_ instance: HTMLVisualInstance, id: UUID) -> Bool {
        instance.requestID == id && instance.page != nil && instance.status == .live
            && !instance.preparing && instance.microphonePresentation == .visible && available()
    }

    func retire(_ id: UUID) async {
        if let page = approved.removeValue(forKey: id)?.page {
            await page.setMicrophoneCaptureState(.none)
        }
    }
}
