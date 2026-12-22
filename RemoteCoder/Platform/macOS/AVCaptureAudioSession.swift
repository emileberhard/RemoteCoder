#if os(macOS)
import AVFoundation

@MainActor
final class AVCaptureAudioSession: CaptureAudioSession {
    func startObserving(_ handler: @escaping @MainActor (CaptureInterruption) -> Void) {}

    @concurrent func isInputAvailable() async -> Bool { AVCaptureDevice.default(for: .audio) != nil }

    @concurrent func activateForRecording() async throws {}

    @concurrent func reactivate() async throws {}

    @concurrent func deactivate() async -> Bool { true }

    @concurrent func preferBuiltInInput(context: String) async throws {}
}
#endif
