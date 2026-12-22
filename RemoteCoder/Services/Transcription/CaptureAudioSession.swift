import Foundation

enum CaptureResumption: Sendable, Equatable {
    case shouldResume
    case shouldNotResume
    case unknown
}

enum CaptureInterruption: Sendable, Equatable {
    case began
    case ended(CaptureResumption)
    case routeChanged(inputLost: Bool, reasonCode: UInt)
}

@MainActor
protocol CaptureAudioSession: AnyObject, Sendable {
    func startObserving(_ handler: @escaping @MainActor (CaptureInterruption) -> Void)
    @concurrent func isInputAvailable() async -> Bool
    @concurrent func activateForRecording() async throws
    @concurrent func reactivate() async throws
    @concurrent func deactivate() async -> Bool
    @concurrent func preferBuiltInInput(context: String) async throws
}
