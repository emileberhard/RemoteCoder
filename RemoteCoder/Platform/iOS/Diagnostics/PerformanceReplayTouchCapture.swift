#if RC_PERF_HARNESS
import CoreMedia
import QuartzCore
import ScreenCaptureKit
import Synchronization
import UIKit

@MainActor
final class PerformanceReplayTouchCapture: NSObject, SCContentSharingPickerObserver {
    nonisolated static let movie = URL.cachesDirectory.appending(path: "perf/touch-video.mp4")
    nonisolated static let report = URL.cachesDirectory.appending(path: "perf/touch-video.json")

    private let observer = TouchObserver()
    nonisolated private let output: FrameLog
    private var stream: ScreenStream?
    private var timeout: Task<Void, Never>?
    private let recording: Bool

    init(window: UIWindow, record: Bool) {
        output = FrameLog(size: window.bounds.size)
        recording = record
    }

    private var stopped = false

    enum Failure: String, Error {
        case noPermission, captureTimedOut, missingRecording, inactive, tooManyEvents
    }

    static func clear() throws {
        for url in [movie, report] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func begin(window: UIWindow) async throws {
        try Self.clear()
        if recording {
            let picker = SCContentSharingPicker.shared
            var config = SCContentSharingPickerConfiguration()
            config.showsMicrophoneControl = false
            config.showsCameraControl = false
            picker.defaultConfiguration = config
            picker.add(self)
            picker.isActive = true
            picker.presentForCurrentApplication()
            try await waitFor(.recording, seconds: 45)
        }
        guard !stopped, window.windowScene?.activationState == .foregroundActive else { throw Failure.inactive }
        observer.cancelsTouchesInView = false
        observer.delaysTouchesBegan = false
        observer.delaysTouchesEnded = false
        window.addGestureRecognizer(observer)
        mark("start")
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(75))
            guard !Task.isCancelled else { return }
            await self?.cancel()
        }
    }

    func mark(_ kind: String) {
        guard observer.view != nil else { return }
        observer.append(kind)
    }

    func finish() async throws {
        guard !stopped, let window = observer.view as? UIWindow, let scene = window.windowScene,
              scene.activationState == .foregroundActive else { throw Failure.inactive }
        mark("end")
        defer { detach() }
        if recording {
            guard let stream else { throw Failure.missingRecording }
            try await stream.value.stopCapture()
            try await waitFor(.finished, seconds: 6)
        }
        let frames = output.frames.withLock { $0 }
        guard frames.count < FrameLog.limit, observer.events.count < TouchObserver.limit else { throw Failure.tooManyEvents }
        let data: [String: Any] = [
            "events": observer.events, "frames": frames, "recorded": recording,
            "width": window.bounds.width, "height": window.bounds.height, "maxFPS": scene.screen.maximumFramesPerSecond,
            "thermal": ProcessInfo.processInfo.thermalState.rawValue, "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled
        ]
        try JSONSerialization.data(withJSONObject: data).write(to: Self.report, options: .atomic)
    }

    private func detach() {
        stopped = true
        if recording {
            let picker = SCContentSharingPicker.shared
            picker.remove(self)
            picker.isActive = false
        }
        timeout?.cancel()
        timeout = nil
        observer.view?.removeGestureRecognizer(observer)
    }

    func cancel() async {
        detach()
        if let stream { try? await stream.value.stopCapture() }
    }

    private func waitFor(_ phase: FrameLog.Phase, seconds: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            let current = try output.phase.withLock { try $0.get() }
            if current == phase, phase != .recording || (stream != nil && UIApplication.shared.applicationState == .active) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.captureTimedOut
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        output.fail(Failure.noPermission)
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) { output.fail(error) }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for current: SCStream?) {
        do {
            let session = try ScreenStream(filter: filter, log: output)
            session.value.startCapture { [self] error in
                if let error { output.fail(error); return }
                Task { @MainActor in
                    if stopped { try? await session.value.stopCapture() }
                    else { stream = session }
                }
            }
        } catch { output.fail(error) }
    }
}

nonisolated private final class ScreenStream: @unchecked Sendable {
    private let filter: SCContentFilter
    private let file: SCRecordingOutput
    let value: SCStream

    init(filter: SCContentFilter, log: FrameLog) throws {
        self.filter = filter
        let config = SCStreamConfiguration()
        config.capturesAudio = false
        config.width = Int(log.size.width.rounded()) * 2
        config.height = Int(log.size.height.rounded()) * 2
        value = SCStream(filter: filter, configuration: config, delegate: log)
        try value.addStreamOutput(log, type: .screen, sampleHandlerQueue: DispatchQueue(label: "performance.frames"))
        let settings = SCRecordingOutputConfiguration()
        settings.outputURL = PerformanceReplayTouchCapture.movie
        file = SCRecordingOutput(configuration: settings, delegate: log)
        try value.addRecordingOutput(file)
    }
}

nonisolated private final class FrameLog: NSObject, SCStreamOutput, SCStreamDelegate, SCRecordingOutputDelegate, Sendable {
    enum Phase { case waiting, recording, finished }
    static let limit = 12_000
    let size: CGSize

    init(size: CGSize) { self.size = size }

    let frames = Mutex<[[Double]]>([])
    let phase = Mutex<Result<Phase, any Error>>(.success(.waiting))

    func fail(_ error: Error) { phase.withLock { $0 = .failure(error) } }

    func stream(_ stream: SCStream, didStopWithError error: Error) { fail(error) }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) { fail(error) }

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        phase.withLock { if case .success(.waiting) = $0 { $0 = .success(.recording) } }
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        phase.withLock { if case .success(.recording) = $0 { $0 = .success(.finished) } }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.imageBuffer != nil else { return }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        guard let time = info?[.displayTime] as? NSNumber else {
            fail(PerformanceReplayTouchCapture.Failure.missingRecording)
            return
        }
        let row = [sample.presentationTimeStamp.seconds, CMClockMakeHostTimeFromSystemUnits(time.uint64Value).seconds]
        frames.withLock { if $0.count < Self.limit { $0.append(row) } }
    }
}

private final class TouchObserver: UIGestureRecognizer {
    static let limit = 12_000
    private(set) var events: [[String: Any]] = []

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    func append(_ kind: String, touch: UITouch? = nil) {
        guard events.count < Self.limit else { return }
        var record: [String: Any] = ["kind": kind, "at": CACurrentMediaTime()]
        if let touch {
            let position = touch.location(in: nil)
            record["timestamp"] = touch.timestamp
            record["x"] = position.x
            record["y"] = position.y
        }
        events.append(record)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { append("down", touch: touch) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { append("move", touch: touch) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { append("up", touch: touch) }
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        append("cancel")
        state = .failed
    }
}
#endif
