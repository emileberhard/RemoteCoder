import Foundation
import Testing
@testable import RemoteCoderCore

@MainActor
struct QuestionEditorTests {
    @Test func localSaveDoesNotImplyAdmissionAndDoubleTapCannotDispatchTwice() async throws {
        let gate = EditorSubmissionGate()
        let id = UUID()
        let prompt = makePrompt()
        let editor = QuestionEditor(prompt: prompt,
            submit: { entries, revision in
                #expect(entries.map(\.index) == [0, 1])
                #expect(revision == QuestionVersion(epoch: "fixture-epoch", revision: 1))
                await gate.wait()
                return id
            }, dismiss: {}, refresh: {}, allowResend: { _ in })
        editor.reconcile(prompt)
        editor.flow.setFreeText("Saved free text", at: 1)
        editor.send(prompt)
        editor.send(prompt)
        await gate.started()
        #expect(editor.isBusy)
        #expect(!editor.wasAdmitted(in: prompt))
        await gate.release()
        #expect(await waitUntil { !editor.isBusy })
        #expect(editor.submissionID == id)
        #expect(!editor.wasAdmitted(in: prompt))
        var admitted = prompt
        admitted.deliveries = [.init(id: id, status: .accepted, indices: [0, 1])]
        #expect(editor.wasAdmitted(in: admitted))
        admitted.deliveries = [.init(id: UUID(), status: .accepted, indices: [0, 1])]
        #expect(!editor.wasAdmitted(in: admitted))
        #expect(await gate.count == 1)
        editor.stop()
    }

    @Test func rejectedSaveKeepsEditingAndExternalPartialAnswerPreservesOtherDraft() async throws {
        enum Failure: LocalizedError { case disk; var errorDescription: String? { "Cannot save the answer" } }
        let prompt = makePrompt()
        let editor = QuestionEditor(prompt: prompt,
            submit: { _, _ in throw Failure.disk }, dismiss: {}, refresh: {}, allowResend: { _ in })
        editor.reconcile(prompt)
        editor.flow.setFreeText("Do not lose my words", at: 1)
        editor.send(prompt)
        #expect(await waitUntil { !editor.isBusy })
        #expect(editor.error == "Cannot save the answer")
        #expect(editor.submissionID == nil)
        let partial = makePrompt(first: .answered)
        editor.reconcile(partial)
        #expect(editor.flow.indices == [1])
        #expect(editor.flow.freeText(at: 1) == "Do not lose my words")
        let entries = try #require(editor.flow.entries(itemID: "q"))
        #expect(entries.map(\.index) == [1])
        #expect(entries.first?.reply.answer == "Do not lose my words")
        editor.stop()
    }

    @Test func dismissedHistoryRequiresExplicitAnswerAnywayAndReceiptStillBlocksDuplicate() {
        let prompt = makePrompt(first: .dismissed, second: .dismissed)
        let editor = QuestionEditor(prompt: prompt,
            submit: { _, _ in UUID() }, dismiss: {}, refresh: {}, allowResend: { _ in })
        editor.reconcile(prompt)
        #expect(editor.flow.indices.isEmpty)
        #expect(!prompt.isPending)
        editor.answerAnyway(prompt)
        #expect(editor.flow.indices == [0, 1])
        #expect(!prompt.isPending)
        var sending = prompt
        sending.deliveries = [.init(id: UUID(), status: .uncertain, indices: [0, 1])]
        editor.reconcile(sending)
        #expect(editor.flow.indices.isEmpty)
        editor.stop()
    }

    @Test func dismissalFailureIsVisibleAndDoesNotManufactureResolution() async throws {
        enum Failure: Error { case full }
        let prompt = makePrompt()
        let editor = QuestionEditor(prompt: prompt,
            submit: { _, _ in UUID() }, dismiss: { throw Failure.full }, refresh: {}, allowResend: { _ in })
        editor.reconcile(prompt)
        editor.dismissQuestion()
        #expect(await waitUntil { !editor.isBusy })
        #expect(editor.error != nil)
        #expect(prompt.isPending)
        #expect(editor.flow.indices == [0, 1])
        editor.stop()
    }

    @Test func replacedHistoryDoesNotReuseAnOldEditorDraft() {
        let prompt = makePrompt()
        var replacement = prompt
        replacement.epoch = "new-history"
        let editor = QuestionEditor(prompt: prompt,
            submit: { _, _ in Issue.record("Old editor must not submit into a new history"); return UUID() },
            dismiss: {}, refresh: {}, allowResend: { _ in })
        editor.flow.setFreeText("Old history draft", at: 0)
        editor.reconcile(replacement)
        editor.send(replacement)
        #expect(editor.flow.indices.isEmpty)
        #expect(!editor.isBusy)
    }
}

private actor EditorSubmissionGate {
    private(set) var count = 0
    private var continuation: CheckedContinuation<Void, Never>?
    private var start: CheckedContinuation<Void, Never>?
    func wait() async {
        count += 1
        start?.resume(); start = nil
        await withCheckedContinuation { continuation = $0 }
    }
    func started() async { if count == 0 { await withCheckedContinuation { start = $0 } } }
    func release() { continuation?.resume(); continuation = nil }
}
