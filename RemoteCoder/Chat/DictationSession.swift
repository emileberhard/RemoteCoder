import DictationLibrary
import Foundation
import Observation
import OSLog
import SpeechKit

@MainActor
protocol DictationHost: AnyObject {
    var voice: VoiceInputController { get }
    var sendsDictationAudio: Bool { get }
    func dictationFailed(_ message: String)
}

enum DictationArrival {
    case spoken(into: ComposerDraft)
    case nothing
}

@MainActor
@Observable
final class DictationSession {
    private enum Source { case capture, handoff, retry }

    private enum OwnedTask: Hashable {
        case finish, handOff, refresh
        case recovery(UUID)
        case retry(UUID)
    }

    private(set) var recoverable: [RecoverableDictation] = []
    private var preparation: (id: UUID, draftID: UUID)?
    var preparingDraftID: UUID? { preparation?.draftID }
    @ObservationIgnored private var captureMode: DictationInputMode?
    @ObservationIgnored private var captureDraft: ComposerDraft?
    @ObservationIgnored private var deleting: Set<UUID> = []
    @ObservationIgnored private var failures: [UUID: Int] = [:]
    @ObservationIgnored private var dictatedDrafts: [UUID: (draft: ComposerDraft, mode: DictationInputMode?, canRetryAudio: Bool)] = [:]
    @ObservationIgnored var currentDraft: @MainActor () -> ComposerDraft? = { nil }
    @ObservationIgnored var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    @ObservationIgnored private var isRetired = false
    @ObservationIgnored private let ownedTasks = OwnedTasks<OwnedTask>()
    @ObservationIgnored private weak var host: (any DictationHost)?
    @ObservationIgnored private let drafts: ComposerDraftStore
    @ObservationIgnored private let logger = AppLogger(category: "DictationSession")

    init(host: any DictationHost, drafts: ComposerDraftStore) {
        self.host = host
        self.drafts = drafts
    }

    func beginCapture(into draft: ComposerDraft, mode: DictationInputMode?) async throws {
        guard drafts.acceptsInput, !isRetired, let voice = host?.voice else { return }
        captureDraft = draft
        captureMode = mode
        try await voice.startAsync { [weak self] in self?.finishForHandOff() }
    }

    func markStopRequested(in draft: ComposerDraft?, mode: DictationInputMode?) {
        guard let voice = host?.voice else { return }
        if let captured = captureDraft, captured === draft {
            captureMode = mode
            if host?.sendsDictationAudio == true, mode == .direct || mode == .file { preparation = (UUID(), captured.id) }
        }
        voice.markStopRequested()
    }

    @discardableResult
    func finish(feedback: ((HapticEvent) -> Void)? = nil, captureInterrupted: Bool = false) async -> DictationArrival {
        guard drafts.acceptsInput, !isRetired else {
            preparation = nil
            return .nothing
        }
        var arrival = DictationArrival.nothing
        let task = ownedTasks.start(.finish) { [weak self] in
            if let self { arrival = await self.finishCapture(feedback: feedback, captureInterrupted: captureInterrupted) }
        }
        await task.value
        return arrival
    }

    private func finishCapture(feedback: ((HapticEvent) -> Void)?, captureInterrupted: Bool) async -> DictationArrival {
        guard let voice = host?.voice else { return .nothing }
        let draft = captureDraft
        let mode = captureMode
        let preparationID = preparation?.draftID == draft?.id ? preparation?.id : nil
        captureDraft = nil
        captureMode = nil
        defer { clearPreparation(preparationID) }
        do {
            try await voice.stopRecording(onCaptureEnded: { feedback?(.commit) })
            let dictation: Dictation
            do { dictation = try await voice.transcribe(prepareAudio: !captureInterrupted && host?.sendsDictationAudio == true) }
            catch {
                if !(error is CancellationError), let draft, let failed = voice.failedTranscription {
                    dictatedDrafts[failed.id] = (draft, mode, failed.canRetryAudio)
                }
                throw error
            }
            guard !isRetired, let draft else { return .nothing }
            let spoke = try await receive(dictation, source: captureInterrupted ? .handoff : .capture, into: draft,
                                          mode: mode, preparationID: preparationID)
            return spoke && !draft.isDiscarded ? .spoken(into: draft) : .nothing
        } catch {
            voice.markTranscriptionEnded()
            if !(error is CancellationError) {
                host?.dictationFailed(error.localizedDescription)
                feedback?(.error)
            }
            refreshRecoverable()
            return .nothing
        }
    }

    /// The microphone is one device-wide resource. A target that leaves the screen
    /// must not keep recording where nobody can see it, and the audio it already
    /// captured belongs in its own draft, so the hand-off completes the
    /// dictation instead of discarding it or leaving the recorder running for the
    /// next host to fight over.
    func finishForHandOff() {
        guard captureDraft != nil, let voice = host?.voice, voice.isRecording else { return }
        voice.markStopRequested()
        ownedTasks.start(.handOff) { [weak self] in
            guard let self, !self.isRetired else { return await voice.stopKeepingRecording() }
            await self.finish(captureInterrupted: true)
        }
    }

    func refreshRecoverable() {
        guard !isRetired, drafts.acceptsInput else { return }
        ownedTasks.start(.refresh) { [weak self] in
            guard let voice = self?.host?.voice else { return }
            let saved: [DictationRecording<ExecutionTarget>]
            do { saved = try await voice.savedRecordings() }
            catch {
                self?.logger.error("saved dictations could not be listed: \(error.localizedDescription)")
                return
            }
            guard let self, !Task.isCancelled, !self.isRetired, self.host?.voice === voice else { return }
            await self.apply(saved, voice: voice)
        }
    }

    func transcribe(_ id: UUID, into draft: ComposerDraft, mode: DictationInputMode?, feedback: @escaping (HapticEvent) -> Void) {
        attempt(id, into: draft, mode: mode, feedback: feedback)
    }

    private func attempt(_ id: UUID, into draft: ComposerDraft, mode: DictationInputMode?, feedback: ((HapticEvent) -> Void)?) {
        guard !isRetired, drafts.acceptsInput, let index = recoverable.firstIndex(where: { $0.id == id }),
              recoverable[index].status != .transcribing else { return }
        recoverable[index].status = .transcribing
        let recording = recoverable[index].recording
        ownedTasks.start(.recovery(id)) { [weak self] in
            guard let voice = self?.host?.voice else { return }
            do {
                let transcript = try await voice.transcribe(recording)
                guard let self, !Task.isCancelled, !self.isRetired else { return }
                let complete = self.host?.sendsDictationAudio == true && self.dictatedDrafts[id]?.canRetryAudio == true && !recording.wasInterrupted
                let audio = complete ? await Dictation.prepareAudio(recording) : nil
                guard !Task.isCancelled, !self.isRetired else { return }
                let result = Dictation(transcript: transcript, recordingID: id, recording: recording,
                                       audioDelivery: complete ? .directOnly : .text, preparedAudio: audio)
                _ = try await self.receive(result, source: .retry, into: draft, mode: mode)
                feedback?(.success)
            } catch {
                guard let self, !Task.isCancelled, !self.isRetired else { return }
                self.recoveryFailed(id, error: error, feedback: feedback)
            }
        }
    }

    func delete(_ id: UUID, feedback: (HapticEvent) -> Void) {
        guard !isRetired, drafts.acceptsInput, let index = recoverable.firstIndex(where: { $0.id == id }),
              recoverable[index].status != .transcribing else { return }
        let recording = recoverable.remove(at: index).recording
        feedback(.commit)
        forgetRetry(id)
        deleting.insert(id)
        ownedTasks.start(.recovery(id)) { [weak self] in
            guard let voice = self?.host?.voice else { return }
            await voice.discard(recording)
            guard let self, !self.isRetired else { return }
            self.deleting.remove(id)
            self.refreshRecoverable()
        }
    }

    func beginQuiescing() { ownedTasks.quiesce() }

    func finishQuiescing() async -> String? {
        await ownedTasks.drain()
        var failure: String?
        do { try await host?.voice.quiesceForTermination() }
        catch { failure = error.localizedDescription }
        captureDraft = nil
        preparation = nil
        return failure
    }

    func resumeAfterTermination() {
        ownedTasks.resume()
        for index in recoverable.indices where recoverable[index].status == .transcribing {
            recoverable[index].status = .waiting
        }
        host?.voice.resumeAfterTermination()
        refreshRecoverable()
    }

    func retire() -> [Task<Void, Never>] {
        isRetired = true
        deleting.removeAll()
        failures.removeAll()
        dictatedDrafts.removeAll()
        preparation = nil
        return ownedTasks.cancelAll()
    }

    private func clearPreparation(_ id: UUID?) {
        if let id, preparation?.id == id { preparation = nil }
    }

    private func receive(_ dictation: Dictation, source: Source, into draft: ComposerDraft,
                         mode: DictationInputMode?, preparationID: UUID? = nil) async throws -> Bool {
        let recordingID = dictation.recordingID
        let transcript = dictation.transcript
        let clip: ComposerDictationClip?
        if host?.sendsDictationAudio != true || dictation.audioDelivery == .text || source == .handoff {
            clip = nil
        } else if let audio = dictation.preparedAudio {
            do {
                clip = try await drafts.stageDictation(audio.data, fileName: audio.fileName, directOnly: dictation.audioDelivery == .directOnly)
            } catch DictationStaging.Failure.full {
                clip = .unavailable("Dictation audio storage is full.")
            } catch {
                clip = .unavailable("The recording could not be saved for sending.")
            }
        } else {
            clip = .unavailable("The recording could not be prepared for sending.")
        }
        guard !isRetired, !Task.isCancelled else {
            if let id = clip?.stagedID { await drafts.releaseUnusedDictation(id) }
            throw CancellationError()
        }
        let status = clip?.diagnosticID ?? "none"
        logger.notice("dictation draft id=\(recordingID) draft=\(draft.id) source=\(source) clip=\(status)")
        let empty = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let asRecording = clip != nil && (mode == .direct || (mode == .file && dictation.audioDelivery == .directAndFile))
        do {
            if empty, case .unavailable(let reason) = clip { throw DictationError.audioRequired(reason) }
            let text = empty && clip != nil ? ConversationInput.audioOnlyLabel : transcript.text
            try await drafts.appendDictation(text, everyone: transcript.removedVoices ? transcript.everyone : nil,
                                             clip: clip, recordingID: recordingID, to: draft, asRecording: asRecording)
        } catch {
            if !isRetired, source == .capture, dictation.audioDelivery != .text {
                dictatedDrafts[recordingID] = (draft, mode, true)
            }
            if let id = clip?.stagedID { await drafts.releaseUnreferencedDictation(id, in: draft) }
            throw DictationError.notAddedToDraft(error)
        }
        clearPreparation(preparationID)
        recoverable.removeAll { $0.id == recordingID }
        forgetRetry(recordingID)
        if await drafts.flush() {
            if let id = clip?.stagedID { await drafts.releaseUnreferencedDictation(id, in: draft) }
            if let recording = dictation.recording {
                if try await drafts.hasSavedReceipt(for: recordingID) {
                    await host?.voice.discard(recording)
                } else {
                    refreshRecoverable()
                }
            }
        }
        return !empty && (!asRecording || draft.document?.recordings.contains { $0.id == recordingID } == true)
    }

    private func apply(_ saved: [DictationRecording<ExecutionTarget>], voice: VoiceInputController) async {
        var received: [DictationRecording<ExecutionTarget>] = []
        var pending: [RecoverableDictation] = []
        do {
            for recording in saved where !deleting.contains(recording.id) {
                if try await drafts.hasSavedReceipt(for: recording.id) {
                    received.append(recording)
                } else {
                    let failure = voice.failedTranscription.flatMap { $0.id == recording.id ? $0.error : nil }
                    let status = recoverable.first { $0.id == recording.id }?.status
                        ?? failure.map { .failed($0.localizedDescription) } ?? .waiting
                    pending.append(RecoverableDictation(recording: recording, status: status))
                }
            }
            let maximumAge = TimeInterval(DictationRecordingStore<ExecutionTarget>.maximumAge.components.seconds)
            try await drafts.removeReceipts(receivedBefore: .now.addingTimeInterval(-maximumAge))
        } catch {
            logger.error("dictation receipts could not be read: \(error.localizedDescription)")
            return
        }
        for item in recoverable where !pending.contains(where: { $0.id == item.id }) {
            forgetRetry(item.id)
        }
        recoverable = pending
        if let failure = voice.failedTranscription, failures[failure.id] == nil,
           let item = pending.first(where: { $0.id == failure.id }), case .failed = item.status {
            scheduleRetry(failure.id, after: failure.error)
        }
        for recording in received { await voice.discard(recording) }
    }

    private func recoveryFailed(_ id: UUID, error: any Error, feedback: ((HapticEvent) -> Void)?) {
        if case .recordingMissing = error as? DictationRecordingError {
            recoverable.removeAll { $0.id == id }
            forgetRetry(id)
            return
        }
        if let index = recoverable.firstIndex(where: { $0.id == id }) {
            recoverable[index].status = .failed(error.localizedDescription)
        }
        if let feedback {
            host?.dictationFailed(error.localizedDescription)
            feedback(.error)
        }
        scheduleRetry(id, after: error)
    }

    private func scheduleRetry(_ id: UUID, after error: any Error) {
        let count = (failures[id] ?? 0) + 1
        failures[id] = count
        guard Self.retryCanFix(error) else {
            ownedTasks.cancel(.retry(id))
            return
        }
        guard let delay = DictationRetrySchedule.delay(afterFailures: count) else { return }
        ownedTasks.start(.retry(id)) { [weak self] in
            guard let sleep = self?.sleep else { return }
            do { try await sleep(delay) } catch { return }
            guard let self, !Task.isCancelled, !self.isRetired, let draft = self.retryDraft(for: id) else { return }
            self.attempt(id, into: draft, mode: dictatedDrafts[id]?.mode, feedback: nil)
        }
    }

    private func retryDraft(for id: UUID) -> ComposerDraft? {
        if let draft = dictatedDrafts[id]?.draft, !draft.isDiscarded { return draft }
        return currentDraft()
    }

    private func forgetRetry(_ id: UUID) {
        failures[id] = nil
        dictatedDrafts[id] = nil
        ownedTasks.cancel(.retry(id))
    }

    private static func retryCanFix(_ error: any Error) -> Bool {
        switch error {
        case is CancellationError: false
        case DictationLibraryError.accountUnavailable, DictationLibraryError.accountChanged,
             DictationLibraryError.invalidConfiguration, DictationLibraryError.noAudio: false
        case DictationError.recordingNotSaved: false
        default: true
        }
    }
}
