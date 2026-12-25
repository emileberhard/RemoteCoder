import Foundation
import Testing
@testable import RemoteCoder

@MainActor
struct RecordingHapticTests {
    private let owner = ExecutionTarget(hostID: UUID())

    @Test func localStopAcknowledgementFollowsCaptureAndSessionRelease() async throws {
        let fixture = HapticFixture()
        defer { fixture.cleanUp() }
        let recordings = try TemporaryDictationRecordings()
        defer { recordings.cleanUp() }
        let recorder = StubVoiceRecorder()
        let controller = VoiceInputController(access: .fixture, owner: owner, transcriber: StubTranscriber(text: "test"),
                                              recorder: recorder, recordings: recordings.store, haptics: fixture.service, voices: recordings.voiceProfiles)
        controller.markRecordingRequested()
        try await controller.startAsync()
        #expect(!fixture.service.canPlay)
        var called = false
        try await controller.stopRecording {
            called = true
            #expect(recorder.didStop)
            #expect(recorder.didDeactivate)
            #expect(fixture.service.canPlay)
            fixture.service.play(.commit)
        }
        try #require(await waitUntil { called })
        #expect(fixture.native.events.last == HapticEvent.commit.recipe)
        #expect(!controller.isTranscribing)
    }

    @Test func stopWithoutARecordingStillTearsDownCaptureWithoutAcknowledgement() async throws {
        let fixture = HapticFixture()
        defer { fixture.cleanUp() }
        let recordings = try TemporaryDictationRecordings()
        defer { recordings.cleanUp() }
        let recorder = StubVoiceRecorder()
        let controller = VoiceInputController(access: .fixture, owner: owner, transcriber: StubTranscriber(text: ""),
                                              recorder: recorder, recordings: recordings.store, haptics: fixture.service, voices: recordings.voiceProfiles)
        controller.markRecordingRequested()
        var acknowledged = false
        await #expect(throws: DictationError.self) {
            try await controller.stopRecording { acknowledged = true }
        }
        #expect(recorder.didStop)
        #expect(!recorder.didDeactivate)
        #expect(!controller.isRecording)
        #expect(!acknowledged)
        #expect(fixture.native.events.isEmpty)
    }

    @Test func failedSessionReleaseDoesNotAcknowledgeStopOrLoseTranscription() async throws {
        let fixture = HapticFixture()
        defer { fixture.cleanUp() }
        let recordings = try TemporaryDictationRecordings()
        defer { recordings.cleanUp() }
        let recorder = ReleaseFailingRecorder()
        let controller = VoiceInputController(access: .fixture, owner: owner, transcriber: StubTranscriber(text: "retained"),
                                              recorder: recorder, recordings: recordings.store, haptics: fixture.service, voices: recordings.voiceProfiles)
        controller.markRecordingRequested()
        try await controller.startAsync()
        var acknowledged = false
        try await controller.stopRecording { acknowledged = true }
        #expect(try await controller.transcribe().transcript.text == "retained")
        #expect(!acknowledged)
        #expect(fixture.native.events.isEmpty)
    }

    @Test func theNextAudioOwnerWaitsUntilDictationReleasesTheSession() async throws {
        let recordings = try TemporaryDictationRecordings()
        defer { recordings.cleanUp() }
        let release = CaptureRelease()
        let held = HeldReleaseRecorder()
        let next = StubVoiceRecorder()
        let controllers = [held, next].map { (recorder: any VoiceInputRecording) in
            VoiceInputController(access: .fixture, owner: owner, transcriber: StubTranscriber(text: "test"), recorder: recorder,
                                 recordings: recordings.store, captureRelease: release, voices: recordings.voiceProfiles)
        }
        controllers[0].markRecordingRequested()
        try await controllers[0].startAsync()
        controllers[0].markStopRequested()
        try await controllers[0].stopRecording()
        try #require(await waitUntil { held.isReleasing })
        #expect(!controllers[0].isRecording)

        let cancelled = Task { await release.wait() }
        cancelled.cancel()
        await cancelled.value

        controllers[1].markRecordingRequested()
        let start = Task { try await controllers[1].startAsync() }
        for _ in 0..<100 { await Task.yield() }
        #expect(!next.didActivate)

        held.release()
        try await start.value
        #expect(next.didActivate)
        controllers[1].markStopRequested()
        try await controllers[1].stopRecording()
        await release.wait()

        controllers[1].markStopRequested()
        await release.wait()
    }

    @Test func failedAudioActivationReleasesSuppressionWithoutFalseReadiness() async throws {
        let fixture = HapticFixture()
        defer { fixture.cleanUp() }
        let recordings = try TemporaryDictationRecordings()
        defer { recordings.cleanUp() }
        let recorder = RefusingRecorder(haptics: fixture.service)
        let controller = VoiceInputController(access: .fixture, owner: owner, transcriber: StubTranscriber(text: ""),
                                              recorder: recorder, recordings: recordings.store, haptics: fixture.service, voices: recordings.voiceProfiles)
        controller.markRecordingRequested()
        await #expect(throws: RefusingRecorder.Failure.self) { try await controller.startAsync() }
        #expect(recorder.wasSuppressedAtActivation)
        #expect(fixture.service.canPlay)
        #expect(fixture.native.events.isEmpty)
        #expect(!controller.isRecording)
    }
}

@MainActor
private final class RefusingRecorder: VoiceInputRecording {
    struct Failure: Error {}
    let haptics: HapticService
    var wasSuppressedAtActivation = false
    init(haptics: HapticService) { self.haptics = haptics }
    func ensurePermission() async throws {}
    func activateSession() async throws {
        wasSuppressedAtActivation = !haptics.canPlay
        throw Failure()
    }
    func deactivateSession() async throws {}
    func start(output: PCM16CaptureOutput) async throws {}
    func stop() {}
    func levels() -> AsyncStream<[Float]> { AsyncStream { $0.finish() } }
}

@MainActor
private final class HeldReleaseRecorder: VoiceInputRecording {
    private var held: CheckedContinuation<Void, Never>?
    var isReleasing: Bool { held != nil }
    func release() { held?.resume(); held = nil }
    func ensurePermission() async throws {}
    func activateSession() async throws {}
    func deactivateSession() async throws { await withCheckedContinuation { held = $0 } }
    func start(output: PCM16CaptureOutput) async throws {
        output.receive(Data(repeating: 1, count: 3_200))
    }
    func stop() {}
    func levels() -> AsyncStream<[Float]> { AsyncStream { $0.finish() } }
}

@MainActor
private final class ReleaseFailingRecorder: VoiceInputRecording {
    struct Failure: Error {}
    func ensurePermission() async throws {}
    func activateSession() async throws {}
    func deactivateSession() async throws { throw Failure() }
    func start(output: PCM16CaptureOutput) async throws {
        output.receive(Data(repeating: 1, count: 3_200))
    }
    func stop() {}
    func levels() -> AsyncStream<[Float]> { AsyncStream { $0.finish() } }
}
