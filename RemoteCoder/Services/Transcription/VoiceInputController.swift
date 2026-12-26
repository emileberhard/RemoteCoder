import Foundation
import OSLog
import Observation
import SpeechKit
import DictationLibrary
import SpeakerRecognition

// MARK: - Voice Input Controller (Recording + Transcribe Orchestration)

/// The microphone side of dictation. Injectable so audio ownership — who records,
/// who stops, whose draft the text lands in — can be tested without touching
/// `AVAudioSession`.
@MainActor
protocol VoiceInputRecording: AnyObject {
    func ensurePermission() async throws
    func activateSession() async throws
    func deactivateSession() async throws
    func start(output: PCM16CaptureOutput) async throws
    func stop()
    func levels() -> AsyncStream<[Float]>
    var captureWasInterrupted: Bool { get }
}

extension VoiceInputRecording {
    var captureWasInterrupted: Bool { false }
}

extension AudioRecorder: VoiceInputRecording {}

@MainActor
@Observable
final class VoiceInputController {
    private struct LiveTranscription {
        let dictation: RealtimeDictation
        let provider: GatewaySpeechProvider
    }

    private struct ActiveDictation {
        let writer: DictationRecordingWriter<ExecutionTarget>
        let live: LiveTranscription?
        let configuration: TranscriptionConfiguration
        let archive: SharedDictationLibrary.Capture?
        let recognition: DictationVoiceSession
    }

    private enum SavedAudio {
        case complete(DictationRecording<ExecutionTarget>)
        case partial(DictationRecording<ExecutionTarget>, any Error)
        case unsaved(any Error)

        var recording: DictationRecording<ExecutionTarget>? {
            switch self {
            case .complete(let recording), .partial(let recording, _): recording
            case .unsaved: nil
            }
        }
    }

    private struct StoppedDictation {
        let recordingID: UUID
        let audio: SavedAudio
        let live: LiveTranscription?
        let configuration: TranscriptionConfiguration
        let archive: SharedDictationLibrary.Capture?
        let stopRequested: ContinuousClock.Instant
        let captureWasInterrupted: Bool
        let recognition: DictationVoiceSession
    }

    private let access: GatewaySpeechAccess
    private let owner: ExecutionTarget
    private let transcriber: TranscriptionService
    private let configuration: @MainActor () -> TranscriptionConfiguration
    private let recorder: any VoiceInputRecording
    private let recordings: DictationRecordingStore<ExecutionTarget>
    private let haptics: HapticService
    private let captureRelease: CaptureRelease
    let library: SharedDictationLibrary?
    private let voices: DictationVoiceProfiles
    private let captureOwner = UUID()
    private let logger = AppLogger(category: "VoiceInput")

    private(set) var failedTranscription: (id: UUID, error: any Error, canRetryAudio: Bool)?
    private(set) var isRecording = false
    private(set) var isTranscribing = false
    private(set) var recordingStartTime: Date?

    @ObservationIgnored private var acceptsCapture = true
    @ObservationIgnored private var captureAccountMonitor: Task<Void, Never>?
    @ObservationIgnored private var starting: Task<Void, any Error>?
    @ObservationIgnored private var stopping: Task<Void, any Error>?
    @ObservationIgnored private var releasing: Task<Void, Never>?
    @ObservationIgnored private var recordingSaveFailure: (any Error)?
    @ObservationIgnored private var active: ActiveDictation?
    @ObservationIgnored private var stopped: StoppedDictation?
    @ObservationIgnored private var inFlightRecordingID: UUID?

    init(
        access: GatewaySpeechAccess,
        owner: ExecutionTarget,
        transcriber: TranscriptionService,
        recorder: any VoiceInputRecording = AudioRecorder(session: AVCaptureAudioSession()),
        recordings: DictationRecordingStore<ExecutionTarget> = .app,
        haptics: HapticService = .shared,
        captureRelease: CaptureRelease = .shared,
        library: SharedDictationLibrary? = nil,
        voices: DictationVoiceProfiles,
        configuration: @escaping @MainActor () -> TranscriptionConfiguration = { .current() }
    ) {
        self.configuration = configuration
        self.access = access
        self.owner = owner
        self.haptics = haptics
        self.captureRelease = captureRelease
        self.library = library
        self.voices = voices
        self.transcriber = transcriber
        self.recorder = recorder
        self.recordings = recordings
    }

    func markRecordingRequested() { isRecording = true }

    func markStopRequested() {
        starting?.cancel()
        captureRelease.begin(owner: captureOwner)
        isRecording = false
        isTranscribing = true
    }

    func markTranscriptionEnded() {
        isTranscribing = false
    }

    func startAsync(handOff: (@MainActor () -> Void)? = nil) async throws {
        guard acceptsCapture else { throw CancellationError() }
        if let handOff { captureRelease.request(owner: captureOwner, handOff: handOff) }
        markRecordingRequested()
        let start = Task { try await openCapture() }
        starting = start
        defer { starting = nil }
        try await start.value
    }

    private func openCapture() async throws {
        VoiceModeDiagnostics.log("recording start requested source=composer")
        do {
            await captureRelease.wait()
            try Task.checkCancellation()
            await VoiceMessagePlayback.interrupt()
            try await recorder.ensurePermission()
            try Task.checkCancellation()
            captureRelease.hold(owner: captureOwner)
            haptics.beginCapture(owner: captureOwner)
            try await recorder.activateSession()
            try Task.checkCancellation()
            try await startRecording()
            recordingStartTime = Date()
            VoiceModeDiagnostics.log("recording started source=composer")
        } catch {
            captureRelease.begin(owner: captureOwner)
            captureAccountMonitor?.cancel()
            captureAccountMonitor = nil
            isRecording = false
            recordingStartTime = nil
            await abandonCapture()
            VoiceModeDiagnostics.log("recording start failed source=composer error=\(error.localizedDescription)")
            throw error
        }
    }

    func stopRecording(onCaptureEnded: (() -> Void)? = nil) async throws {
        if let stopping { try await stopping.value; return }
        let task = Task { try await stopCapture(onCaptureEnded: onCaptureEnded) }
        stopping = task
        defer { stopping = nil }
        try await task.value
    }

    private func stopCapture(onCaptureEnded: (() -> Void)?) async throws {
        let stopRequested = ContinuousClock.now
        captureRelease.begin(owner: captureOwner)
        VoiceModeDiagnostics.log("recording stop requested")
        if let starting {
            starting.cancel()
            _ = await starting.result
            guard active != nil else { throw CancellationError() }
        }
        recorder.stop()
        let captureWasInterrupted = recorder.captureWasInterrupted
        guard let active else {
            // Stopping without a recording must still stop capture and release its
            // haptic suppression; otherwise every later control stays silent.
            await abandonCapture()
            isRecording = false
            recordingStartTime = nil
            if isTranscribing { throw CancellationError() }
            throw DictationError.noActiveRecording
        }
        self.active = nil
        if active.recognition.isActive {
            let recognition = active.recognition
            let transcriber = transcriber
            let configuration = active.configuration
            await recognition.finish { pcm, uploaded in
                try await transcriber.speakerPhrases(pcm, configuration: configuration, uploadFinished: uploaded)
            }
        }
        if let archive = active.archive { library?.finish(archive) }
        let audio = await Self.finish(active.writer)
        switch audio {
        case .complete: break
        case .partial(_, let error), .unsaved(let error): recordingSaveFailure = error
        }
        active.live?.dictation.endInput()
        releasing = Task { await releaseCapture(onCaptureEnded) }
        isRecording = false
        recordingStartTime = nil
        stopped = StoppedDictation(recordingID: active.writer.id, audio: audio, live: active.live, configuration: active.configuration,
                                   archive: active.archive, stopRequested: stopRequested, captureWasInterrupted: captureWasInterrupted,
                                   recognition: active.recognition)
        await recordAttempt(recordingID: active.writer.id, audio: audio, outcome: "stopped")
        VoiceModeDiagnostics.log("recording segment stopped")
    }

    private func abandonCapture() async {
        if captureRelease.isHeld(by: captureOwner) { try? await recorder.deactivateSession() }
        haptics.endCapture(owner: captureOwner)
        captureRelease.finish(owner: captureOwner)
    }

    private func releaseCapture(_ onCaptureEnded: (() -> Void)?) async {
        let released: Bool
        do { try await recorder.deactivateSession(); released = true }
        catch {
            released = false
            logger.error("Capture stopped but audio session release failed: \(error.localizedDescription)")
        }
        // The capture graph has stopped even if the session release failed. Keep
        // transcribing the retained recording, but do not promise a tactile stop.
        haptics.endCapture(owner: captureOwner)
        captureRelease.finish(owner: captureOwner)
        if released { onCaptureEnded?() }
    }

    func stopKeepingRecording() async {
        defer { captureAccountMonitor?.cancel(); captureAccountMonitor = nil }
        do {
            try await stopRecording()
            try await keepStoppedRecording()
        } catch {
            isTranscribing = false
            logger.error("Dictation stopped without a kept recording: \(error.localizedDescription)")
        }
    }

    private func keepStoppedRecording() async throws {
        guard let stopped else { return }
        self.stopped = nil
        inFlightRecordingID = nil
        isTranscribing = false
        await stopped.live?.dictation.cancel()
        await stopped.recognition.cancel()
        switch stopped.audio {
        case .complete: break
        case .partial(_, let error), .unsaved(let error): throw DictationError.recordingNotSaved(error)
        }
    }

    func beginQuiescing() {
        acceptsCapture = false
        starting?.cancel()
    }

    func quiesceForTermination() async throws {
        defer { captureAccountMonitor?.cancel(); captureAccountMonitor = nil }
        beginQuiescing()
        _ = await starting?.result
        await active?.live?.dictation.cancel()
        await active?.recognition.cancel()
        if active != nil || stopping != nil { try await stopRecording() }
        await releasing?.value
        try await keepStoppedRecording()
        await library?.finishArchiving()
        if let recordingSaveFailure { throw DictationError.recordingNotSaved(recordingSaveFailure) }
    }

    func resumeAfterTermination() { acceptsCapture = true }

    func transcribe(prepareAudio: Bool = false) async throws -> Dictation {
        guard let stopped else { throw DictationError.noStoppedRecording }
        self.stopped = nil
        isTranscribing = true
        defer {
            isTranscribing = false
            if inFlightRecordingID == stopped.recordingID { inFlightRecordingID = nil }
        }
        defer { captureAccountMonitor?.cancel(); captureAccountMonitor = nil }
        let preparation = prepareAudio && !stopped.captureWasInterrupted ? Self.prepareAudio(stopped.audio) : nil
        defer { preparation?.cancel() }
        do {
            var result = try await withAccount(stopped.archive?.account) { [self] in try await transcribe(stopped) }
            if let preparation {
                result.preparedAudio = await withTaskCancellationHandler {
                    await preparation.value
                } onCancel: { preparation.cancel() }
                try Task.checkCancellation()
            }
            if failedTranscription?.id == stopped.recordingID { failedTranscription = nil }
            await recordAttempt(recordingID: stopped.recordingID, audio: stopped.audio, outcome: "text")
            await releasing?.value
            return result
        } catch {
            await releasing?.value
            if !(error is CancellationError) {
                failedTranscription = (stopped.recordingID, error, preparation != nil)
                logger.error("dictation failed id=\(stopped.recordingID) error=\(error.localizedDescription)")
            }
            await recordAttempt(recordingID: stopped.recordingID, audio: stopped.audio,
                                outcome: error is CancellationError ? "cancelled" : "failed")
            await stopped.live?.dictation.cancel()
            await stopped.recognition.cancel()
            if let archive = stopped.archive, archive.writer != nil {
                library?.failure(recordingID: stopped.recordingID, plan: archive.plan, error: error)
            }
            throw error
        }
    }

    private static func prepareAudio(_ audio: SavedAudio) -> Task<TranscriptionAudio?, Never>? {
        guard case .complete(let recording) = audio, !recording.wasInterrupted else { return nil }
        return Task { await Dictation.prepareAudio(recording) }
    }

    private func transcribe(_ stopped: StoppedDictation) async throws -> Dictation {
        VoiceModeDiagnostics.log("transcription started")
        if let live = stopped.live {
            do {
                let raw = try await live.dictation.finish()
                let model = stopped.configuration.model.libraryID
                let result = try await resolveVoices(DictationTranscript(text: raw, model: model), stopped: stopped)
                try Task.checkCancellation()
                let transcript = archiveResult(result.transcript, recordingID: stopped.recordingID, plan: stopped.archive?.plan)
                Self.logTranscribed(stopped, route: "realtime", model: transcript.model, characters: transcript.text.count)
                return captureResult(transcript, stopped: stopped, fileEligible: result.fileEligible)
            } catch let error as RealtimeDictationError {
                try await access.refreshIfUnauthorized(error)
                let explained = access.explain(error, provider: live.provider)
                VoiceModeDiagnostics.log("realtime transcription failed; transcribing the saved recording id=\(stopped.recordingID) error=\(explained.localizedDescription)")
                await recordAttempt(recordingID: stopped.recordingID, audio: stopped.audio, outcome: "fallback")
            }
        }
        let route: StaticString = stopped.live == nil ? "saved" : "fallback"
        let recording: DictationRecording<ExecutionTarget>
        switch stopped.audio {
        case .complete(let saved): recording = saved
        case .partial(_, let error), .unsaved(let error): throw DictationError.recordingNotSaved(error)
        }
        let raw = try await transcribe(recording, configuration: stopped.configuration)
        let result = try await resolveVoices(raw, stopped: stopped)
        try Task.checkCancellation()
        let transcript = archiveResult(result.transcript, recordingID: recording.id, plan: stopped.archive?.plan)
        Self.logTranscribed(stopped, route: route, model: transcript.model, characters: transcript.text.count)
        return captureResult(transcript, stopped: stopped, fileEligible: result.fileEligible)
    }

    private func captureResult(_ transcript: DictationTranscript, stopped: StoppedDictation, fileEligible: Bool) -> Dictation {
        let delivery: Dictation.AudioDelivery
        if case .complete(let recording) = stopped.audio, !recording.wasInterrupted, !stopped.captureWasInterrupted {
            delivery = stopped.configuration.voices == .onlyMine && !fileEligible ? .directOnly : .directAndFile
        } else {
            delivery = .text
        }
        let check = transcript.outcome
        let counts = check.flatMap { outcome -> String? in
            guard outcome.path == .keptEveryone || outcome.path == .filtered else { return nil }
            return " labels=\(outcome.labelCount) dropped=\(outcome.droppedCount)"
        } ?? ""
        logger.notice("dictation capture id=\(stopped.recordingID) interrupted=\(stopped.captureWasInterrupted) delivery=\(delivery) voices=\(stopped.configuration.voices.rawValue) check=\(check?.path.rawValue ?? "none")\(counts)")
        return .init(transcript: transcript, recordingID: stopped.recordingID, recording: stopped.audio.recording, audioDelivery: delivery)
    }

    private func resolveVoices(_ original: DictationTranscript, stopped: StoppedDictation) async throws -> (transcript: DictationTranscript, fileEligible: Bool) {
        let recognition = stopped.recognition
        do {
            let result = try await recognition.resolve(original)
            switch result.check {
            case .success(let check): voices.checked(check, hostID: owner.hostID)
            case .failure(let error): voices.failed(error, stage: .filter, hostID: owner.hostID)
            case nil: return (result.transcript, result.fileEligible)
            }
            let upload = result.upload.map { String(Self.milliseconds($0)) } ?? "unknown"
            let check = try? result.check?.get()
            let completion = check?.labelledReplyTime.map { String(Self.milliseconds($0)) } ?? "unknown"
            let trigger = check?.labelRequest?.rawValue ?? "none"
            VoiceModeDiagnostics.log("dictation voice check outcome=\(result.transcript.outcome?.path.rawValue ?? "unknown") labels_trigger=\(trigger) upload_ms=\(upload) labelled_reply_ms=\(completion) added_wait_ms=\(Self.milliseconds(result.wait))")
            await recognition.cancel()
            return (result.transcript, result.fileEligible)
        } catch is CancellationError where !Task.isCancelled {
            await recognition.cancel()
            return (original, false)
        } catch {
            await recognition.cancel()
            throw error
        }
    }

    private func recordAttempt(recordingID: UUID, audio: SavedAudio, outcome: String) async {
        let origin = (try? await access.credentials.cachedOrigin())?.absoluteString ?? "unknown"
        let duration = audio.recording.map { String(Self.milliseconds($0.duration)) } ?? "unknown"
        logger.notice("dictation attempt id=\(recordingID) configured_origin=\(origin) audio_ms=\(duration) outcome=\(outcome)")
        Task { await DiagnosticsOutbox.shared.persistPending(.speech) }
    }

    private static func logTranscribed(_ stopped: StoppedDictation, route: StaticString, model: String, characters: Int) {
        let stopToText = ContinuousClock.now - stopped.stopRequested
        let audio = stopped.audio.recording.map { "\(milliseconds($0.duration))" } ?? "unknown"
        VoiceModeDiagnostics.log("dictation transcribed route=\(route) model=\(model) audio_ms=\(audio) stop_to_text_ms=\(milliseconds(stopToText)) characters=\(characters)")
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int((duration / .milliseconds(1)).rounded())
    }

    /// Archived recordings retain their frozen plan; older recovery recordings
    /// use the current local settings.
    func transcribe(_ recording: DictationRecording<ExecutionTarget>) async throws -> DictationTranscript {
        let local = configuration()
        let resolved = try await library?.plan(for: recording.id)
        let configuration = try resolved.map { try TranscriptionConfiguration(plan: $0.plan, local: local) } ?? local
        await recordAttempt(recordingID: recording.id, audio: .complete(recording), outcome: "retry")
        do {
            let result = try await withAccount(resolved?.account) { [self] in
                let raw = try await transcribe(recording, configuration: configuration)
                try Task.checkCancellation()
                let result = archiveResult(raw, recordingID: recording.id, plan: resolved?.plan)
                VoiceModeDiagnostics.log("saved recording transcribed characters=\(result.text.count)")
                return result
            }
            await recordAttempt(recordingID: recording.id, audio: .complete(recording), outcome: "text")
            return result
        } catch {
            if !(error is CancellationError) {
                logger.error("saved dictation failed id=\(recording.id) error=\(error.localizedDescription)")
            }
            await recordAttempt(recordingID: recording.id, audio: .complete(recording),
                                outcome: error is CancellationError ? "cancelled" : "failed")
            throw error
        }
    }

    private func transcribe(_ recording: DictationRecording<ExecutionTarget>, configuration: TranscriptionConfiguration) async throws -> DictationTranscript {
        do {
            return try await transcriber.transcribe(recording, configuration: configuration)
        } catch RemoteCoderTranscriptionService.ServiceError.emptyResponse {
            return DictationTranscript(text: "", model: configuration.model.batchLibraryID)
        } catch {
            VoiceModeDiagnostics.log("transcription failed error=\(error.localizedDescription)")
            throw error
        }
    }

    func savedRecordings() async throws -> [DictationRecording<ExecutionTarget>] {
        let listed = try await recordings.recordings()
        return listed.filter { $0.owner == owner && $0.id != inFlightRecordingID }
    }

    func discard(_ recording: DictationRecording<ExecutionTarget>) async {
        do {
            try await recordings.discard(recording)
        } catch {
            logger.error("saved dictation could not be discarded: \(error.localizedDescription)")
        }
    }

    func levels() -> AsyncStream<[Float]> {
        recorder.levels()
    }

    private func prepareRecognition() async -> DictationVoiceSession {
        do { return DictationVoiceSession(state: .active(try await voices.makeCheck(for: owner.hostID))) }
        catch { return DictationVoiceSession(state: .unavailable(error)) }
    }

    private func startRecording() async throws {
        let local = configuration()
        let archive = try await library?.prepare(configuration: local)
        var recoveryWriter: DictationRecordingWriter<ExecutionTarget>?
        var liveDictation: RealtimeDictation?
        var recognition = DictationVoiceSession(state: .off)
        do {
            captureAccountMonitor?.cancel()
            captureAccountMonitor = nil
            if let archive, let account = archive.account, let library {
                try await library.validateAccount(account)
                captureAccountMonitor = Task { [weak self] in
                    guard (try? await library.waitForAccountChange(from: account)) != nil else { return }
                    await self?.captureAccountChanged(id: archive.id)
                }
            }
            let configuration = try archive.map { try TranscriptionConfiguration(plan: $0.plan, local: local) } ?? local
            let realtime: RealtimeTranscription?
            if configuration.voices == .onlyMine {
                async let preparedRecognition = prepareRecognition()
                do { realtime = try await transcriber.makeRealtimeTranscription(configuration: configuration) }
                catch { await preparedRecognition.cancel(); throw error }
                recognition = await preparedRecognition
            } else {
                realtime = try await transcriber.makeRealtimeTranscription(configuration: configuration)
            }
            if let account = archive?.account { try await library?.validateAccount(account) }
            try Task.checkCancellation()
            let sampleRate = realtime?.session.sampleRate ?? TranscriptionCapture.batchSampleRate
            let live = realtime.map { LiveTranscription(dictation: RealtimeDictation(session: $0.session), provider: $0.provider) }
            let dictation = live?.dictation
            liveDictation = dictation
            let writer: DictationRecordingWriter<ExecutionTarget>
            if let archive {
                writer = try await recordings.startRecording(id: archive.id, owner: owner, sampleRate: sampleRate)
            } else {
                writer = try await recordings.startRecording(owner: owner, sampleRate: sampleRate)
            }
            recoveryWriter = writer
            try Task.checkCancellation()
            var output = PCM16CaptureOutput(sampleRate: sampleRate) { chunk in
                writer.append(chunk)
                dictation?.append(chunk)
            }
            if let original = archive?.writer {
                output.configureOriginal = { try original.configure(format: $0) }
                output.receiveOriginal = { original.append($0) }
            }
            if recognition.isActive {
                let recognition = recognition
                output.receiveRecognition = { recognition.append($0) }
                output.recognitionFailed = { recognition.invalidate($0) }
            }
            try await recorder.start(output: output)
            if let account = archive?.account { try await library?.validateAccount(account) }
            active = ActiveDictation(writer: writer, live: live, configuration: configuration, archive: archive,
                                     recognition: recognition)
            inFlightRecordingID = writer.id
        } catch {
            recorder.stop()
            await liveDictation?.cancel()
            await recognition.cancel()
            if let recoveryWriter { await recordings.closeAfterFailedStart(recoveryWriter) }
            if let archive { library?.finish(archive) }
            captureAccountMonitor?.cancel()
            captureAccountMonitor = nil
            throw error
        }
    }

    private func captureAccountChanged(id: UUID) async {
        starting?.cancel()
        if active?.writer.id == id {
            await active?.live?.dictation.cancel()
            await active?.recognition.cancel()
            do { try await stopRecording() }
            catch { logger.error("account-change capture stop failed: \(error.localizedDescription)") }
        }
        if stopped?.recordingID == id {
            await stopped?.live?.dictation.cancel()
            await stopped?.recognition.cancel()
            stopped = nil
        }
        if inFlightRecordingID == id { inFlightRecordingID = nil }
        isTranscribing = false
        library?.accountChanged()
    }

    private func withAccount<Value: Sendable>(_ account: DictationAccountSession?,
        operation: @escaping @MainActor @Sendable () async throws -> Value) async throws -> Value {
        guard let account, let library else { return try await operation() }
        try await library.validateAccount(account)
        let result = try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await library.waitForAccountChange(from: account)
                throw DictationLibraryError.accountChanged
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
        try await library.validateAccount(account)
        return result
    }

    private func archiveResult(_ transcript: DictationTranscript, recordingID: UUID, plan: DictationLibrary.DictationPlan?) -> DictationTranscript {
        guard let plan, let library else { return transcript }
        return library.result(transcript, recordingID: recordingID, plan: plan)
    }

    private static func finish(_ writer: DictationRecordingWriter<ExecutionTarget>) async -> SavedAudio {
        do {
            return .complete(try await writer.finish())
        } catch let incomplete as IncompleteDictationRecording<ExecutionTarget> {
            return .partial(incomplete.recording, incomplete.cause)
        } catch {
            return .unsaved(error)
        }
    }
}
