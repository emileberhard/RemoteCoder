import Foundation

@MainActor
final class CaptureRelease {
    static let shared = CaptureRelease()
    private var handOffs: [UUID: @MainActor () -> Void] = [:]
    private var holding: Set<UUID> = []
    private var releasing: Set<UUID> = []
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func request(owner: UUID, handOff: @escaping @MainActor () -> Void) {
        handOffs[owner] = handOff
    }

    func hold(owner: UUID) { holding.insert(owner) }

    func isHeld(by owner: UUID) -> Bool { holding.contains(owner) }

    func begin(owner: UUID) {
        handOffs[owner] = nil
        if isHeld(by: owner) { releasing.insert(owner) }
    }

    func finish(owner: UUID) {
        holding.remove(owner)
        releasing.remove(owner)
        guard releasing.isEmpty else { return }
        for id in Array(waiters.keys) { resume(id) }
    }

    func handOffToCall() async {
        for handOff in handOffs.values { handOff() }
        await VoiceMessagePlayback.interrupt()
        await wait()
    }

    func wait() async {
        guard !releasing.isEmpty else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiters[id] = $0 }
        } onCancel: {
            Task { @MainActor in resume(id) }
        }
    }

    private func resume(_ id: UUID) { waiters.removeValue(forKey: id)?.resume() }
}
