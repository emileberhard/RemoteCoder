import Foundation
import Synchronization
import Testing
@testable import RemoteCoderCore

@MainActor
struct ComposerDocumentTests {
    @Test func everyFilteredDictationCanBeRestoredAfterUnrelatedEdits() {
        let document = ComposerDocument(content: .init(runs: []), onChange: {})
        document.edit(.dictation("First.", everyone: "First. Background one."))
        document.edit(.dictation("Second.", everyone: "Second. Background two."))
        document.edit(.replace(NSRange(location: 0, length: 0), .init(runs: [.text("Prefix ")])))
        #expect(document.dictationRestores.count == 2)
        document.restoreEveryone()
        #expect(document.content.expandedText == "Prefix First. Background one. Second. Background two.")
        #expect(document.dictationRestores.isEmpty)
    }

    @Test func replacingFilteredWordsRemovesTheirRestoreAction() {
        let document = ComposerDocument(content: .init(runs: []), onChange: {})
        document.edit(.dictation("Mine.", everyone: "Mine. Background."))
        document.edit(.replaceAll(.init(runs: [.text("Replacement")])) )
        #expect(document.dictationRestores.isEmpty)
        document.restoreEveryone()
        #expect(document.content.expandedText == "Replacement")
    }

    @Test func mountedEditorRecordsRestoresAndTypingInsideInvalidatesThem() throws {
        let document = ComposerDocument(content: .init(runs: [.text("Prefix ")]), onChange: {})
        let storage = NSMutableAttributedString(attributedString: document.buffer)
        let editor = try #require(document.mount(storage, editor: { request in
            guard let (range, content) = document.replacement(for: request.edit) else { request.complete(.success(())); return }
            let inserted = ComposerDocument.attributed(content)
            let removed = storage.attributedSubstring(from: range).string
            storage.replaceCharacters(in: range, with: inserted)
            document.changedCharacters(in: range, removed: removed, inserted: inserted.string)
            document.didApply(request.edit, range: range, content: content)
            request.complete(.success(()))
        }, select: { _ in }, isComposing: { false }, onRetire: {}))
        defer { document.unmount(editor) }
        document.select(NSRange(location: storage.length, length: 0), in: editor)
        document.edit(.dictation("Mine.", everyone: " \nMine. Background. \n"))
        document.restoreEveryone()
        #expect(storage.string == "Prefix Mine. Background.")
        document.select(NSRange(location: storage.length, length: 0), in: editor)
        document.edit(.dictation("More.", everyone: "More. Other."))
        let range = try #require(document.dictationRestores.first)
        let typed = NSRange(location: range.location + 1, length: 0)
        storage.replaceCharacters(in: typed, with: "x")
        document.changedCharacters(in: typed, removed: "", inserted: "x")
        #expect(document.dictationRestores.isEmpty)
    }

    @Test(arguments: ["", " \n\t "])
    func blankPastesRemainPlainTextAcrossPersistenceAndCannotEnableSending(_ whitespace: String) throws {
        let standalone = ComposerDocumentContent(runs: [.paste(.init(id: UUID(), text: whitespace))])
        #expect(try JSONDecoder().decode(ComposerDocumentContent.self, from: JSONEncoder().encode(standalone)) == standalone)
        #expect(standalone.expandedText == whitespace)
        #expect(standalone.pasted.isEmpty)
        #expect(standalone.runs.isEmpty == whitespace.isEmpty)
        let content = ComposerDocumentContent(runs: [.text(" "), .paste(.init(id: UUID(), text: whitespace))])
        let encoded = try JSONEncoder().encode(content)
        let decoded = try JSONDecoder().decode(ComposerDocumentContent.self, from: encoded)
        let document = ComposerDocument(content: decoded, onChange: {})
        #expect(document.content.expandedText == " " + whitespace)
        #expect(document.content.pasted.isEmpty)
        #expect(!document.hasContent)
        #expect(document.controlText.isEmpty)
        let useful = PastedTextPromptBlock.Entry(id: UUID(), text: "  useful content\n")
        document.edit(.append(.init(runs: [.paste(useful)])))
        #expect(document.hasContent)
        #expect(document.content.pasted == [useful])
        #expect(document.content.expandedText == " " + whitespace + useful.text)
    }

    @Test(arguments: ["", " \n "])
    func aRestoredMessageBecomesAnEmptyComposersDraft(_ blank: String) {
        let document = ComposerDocument(content: .init(runs: blank.isEmpty ? [] : [.text(blank)]), onChange: {})
        document.edit(.appendParagraph(.init(runs: [.text("Queued")])))
        #expect(document.content == .init(runs: [.text("Queued")]))
    }

    @Test func aRestoredMessageFollowsTypedTextAfterABlankLineWithDistinctPastes() {
        let paste = PastedTextPromptBlock.Entry(id: UUID(), text: "Log")
        let document = ComposerDocument(content: .init(runs: [.text("Typed "), .paste(paste)]), onChange: {})
        document.edit(.appendParagraph(.init(runs: [.text("Queued "), .paste(paste)])))
        let content = document.content
        #expect(content.expandedText == "Typed Log\n\nQueued Log")
        #expect(content.pasted.count == 2)
        #expect(content.pasted.first?.id == paste.id)
        #expect(content.pasted.last?.id != paste.id)
    }

    @Test func boundedControlsKeepSlashMeaningAfterLeadingWhitespaceAndRangeEdits() {
        let spaces = String(repeating: " ", count: 10_000)
        let document = ComposerDocument(content: .init(runs: [.text(spaces + "/compact")]), onChange: {})
        #expect(document.controlText == "/compact")
        document.edit(.replace(NSRange(location: 10_000, length: 8), .init(runs: [.text("hello")])))
        #expect(document.controlText == ComposerDocument.messageControlText)
        document.edit(.replace(NSRange(location: 0, length: 10_000), .init(runs: [])))
        #expect(document.controlText == ComposerDocument.messageControlText)
        document.edit(.replace(NSRange(location: 0, length: 5), .init(runs: [])))
        #expect(document.controlText.isEmpty)
        document.edit(.insert(.init(runs: [.text("  restored")])) )
        #expect(document.controlText == ComposerDocument.messageControlText)
        document.edit(.replaceAll(.init(runs: [.text(spaces + "/compact" + spaces)])))
        #expect(ComposerSlashCommand.parse(document.controlText) == .command(.compact))
        document.edit(.append(.init(runs: [.text("argument")])))
        #expect(ComposerSlashCommand.parse(document.controlText) == .unexpectedArguments(.compact))
    }

    @Test func typingOnlyAnnouncesWhatItChanges() {
        let document = ComposerDocument(content: .init(runs: []), onChange: {})
        func announces(_ edit: ComposerDocument.Edit) -> Bool {
            let announced = Mutex(false)
            withObservationTracking {
                _ = (document.isEmpty, document.hasContent, document.hasEditableContent, document.recordings, document.controlText, document.isComposing)
            } onChange: { announced.withLock { $0 = true } }
            document.edit(edit)
            return announced.withLock { $0 }
        }
        func typed(_ text: String) -> ComposerDocument.Edit { .append(.init(runs: [.text(text)])) }
        #expect(announces(typed("H")))
        #expect(!announces(typed("ow does ")))
        #expect(!announces(typed("this feel?")))
        #expect(document.content.expandedText == "How does this feel?")
        #expect(announces(.replaceAll(.init(runs: [.text("/com")]))))
        #expect(announces(typed("pact")))
        #expect(ComposerSlashCommand.parse(document.controlText) == .command(.compact))
        #expect(announces(.replaceAll(.init(runs: []))))
        #expect(document.isEmpty && !document.hasContent && document.controlText.isEmpty)
    }

    @Test func rangeEditsPreserveChipIdentityAndDictationOrder() throws {
        let id = UUID()
        let document = ComposerDocument(content: .init(runs: [.text("one four")]), onChange: {})
        document.selection = NSRange(location: 4, length: 0)
        document.edit(.insert(.init(runs: [.paste(.init(id: id, text: "two")), .text(" three ")])))
        #expect(document.content.expandedText == "one two three four")
        #expect(document.content.pasted.first?.id == id)
        document.edit(.updatePaste(id, "updated two"))
        #expect(document.content.expandedText == "one updated two three four")
        #expect(document.content.pasted.first?.id == id)
        document.edit(.replace(NSRange(location: 4, length: 1), .init(runs: [])))
        #expect(document.content.expandedText == "one  three four")
        document.edit(.updatePaste(id, "late edit"))
        #expect(document.content.pasted.isEmpty)
    }

    @Test func persistedDocumentKeepsInlineOrderAndMediaSeparate() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "inline-draft-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComposerDraftStore(directory: directory)
        let draft = try #require(await store.draft(for: .newChatFixture))
        store.setText("before after", in: draft)
        let document = store.document(for: draft)
        document.selection = NSRange(location: 7, length: 0)
        let paste = ComposerAttachment.text("pasted content")
        store.setAttachments([paste], in: draft)
        store.appendText("dictation", to: draft)
        #expect(await store.flush())
        let reopened = ComposerDraftStore(directory: directory)
        let restored = try #require(await reopened.draft(for: .newChatFixture))
        #expect(reopened.document(for: restored).content.expandedText == "before pasted content dictation after")
        #expect(reopened.document(for: restored).content.pasted.first?.id == paste.id)
        #expect(restored.attachments.isEmpty)
        #expect(restored.text == "before pasted content dictation after")
    }

    @Test func markedInputDefersEditsAcrossSharedEditorsAndCancellationRemovesOnlyItsRequest() async throws {
        let document = ComposerDocument(content: .init(runs: [.text("before")]), onChange: {})
        let storage = NSMutableAttributedString(attributedString: document.buffer)
        var composing = true
        var applied: [ComposerDocument.Edit] = []
        let first = try #require(document.mount(storage, editor: { request in
            applied.append(request.edit)
            request.complete(.success(()))
        }, select: { _ in }, isComposing: { composing }, onRetire: {}))
        let second = try #require(document.mount(storage, editor: { request in
            applied.append(request.edit)
            request.complete(.success(()))
        }, select: { _ in }, isComposing: { false }, onRetire: {}))
        document.activate(second)
        document.select(NSRange(location: 6, length: 0), in: second)
        document.edit(.insert(.init(runs: [.paste(.init(id: UUID(), text: "pending paste"))])))
        #expect(applied.isEmpty)
        #expect(document.buffer === storage)
        let (started, continuation) = AsyncStream<Void>.makeStream()
        let canceled = Task { @MainActor in
            continuation.yield(())
            try await document.apply(.dictation("canceled dictation"))
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        canceled.cancel()
        do { try await canceled.value; Issue.record("Canceled deferred edit completed") }
        catch is CancellationError {}
        composing = false
        document.editorStateChanged()
        #expect(applied.count == 1)
        if case .insert(let content) = applied.first { #expect(content.pasted.first?.text == "pending paste") }
        else { Issue.record("The surviving paste was replaced") }
        document.unmount(second)
        document.unmount(first)
        #expect(document.buffer !== storage)
    }
}

@MainActor
struct ComposerDictationAudioTests {
    private let first = DictationUploadReference(uploadId: "11111111-1111-4111-8111-111111111111", sha256: String(repeating: "a", count: 64))
    private let second = DictationUploadReference(uploadId: "22222222-2222-4222-8222-222222222222", sha256: String(repeating: "b", count: 64))

    @Test func editingOneDictationKeepsTheOtherInPlaceAcrossUnicodeAndPaste() {
        let paste = PastedTextPromptBlock.Entry(id: UUID(), text: "literal pasted code")
        let doc = ComposerDocument(content: .init(runs: [.text("🪄 lead"), .paste(paste), .text("tail")])) {}
        doc.selection = NSRange(location: 8, length: 0)
        doc.edit(.dictation("First.", clip: .uploaded(first)))
        doc.selection = NSRange(location: doc.length, length: 0)
        doc.edit(.dictation("Second.", clip: .uploaded(second)))
        doc.edit(.replace(NSRange(location: 0, length: 0), .init(runs: [.text("é")])))

        let firstSpan = (doc.buffer.string as NSString).range(of: "First.")
        doc.edit(.replace(NSRange(location: firstSpan.location + 1, length: 1), .init(runs: [.text("X")])))
        doc.edit(.replace(NSRange(location: firstSpan.location + 1, length: 1), .init(runs: [.text("i")])))
        doc.edit(.replace(NSRange(location: doc.length - 7, length: 0), .init(runs: [.text("[")])))
        doc.edit(.replace(NSRange(location: doc.length, length: 0), .init(runs: [.text("]")])))

        let parts = doc.fragment.dispatchParts()
        #expect(parts.compactMap(\.clip) == [.uploaded(second)])
        #expect(parts.map(\.text).joined() == doc.content.prompt)
        #expect(parts.last?.text == "]")
        #expect(parts.first?.text.hasSuffix("[") == true)
        #expect(parts.dropFirst().first?.text == "Second.")
    }

    @Test func queueReceiptRestoresTheBindingAndLegacyStringsStillDecode() throws {
        let draft = ComposerDocument(content: .init(runs: [.text("Typed")])) {}
        draft.selection = NSRange(location: draft.length, length: 0)
        draft.edit(.dictation("spoken", clip: .uploaded(first)))
        let input = ConversationInput(parts: [.text(text: "Typed ", textElements: []), .dictation(text: "spoken", reference: first)])
        let decoded = try JSONDecoder().decode(ConversationInput.self, from: JSONEncoder().encode(input))
        #expect(decoded == input)
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded.wireInput(supportsAudio: true))) as? [[String: String]]
        #expect(sent == [
            ["type": "text", "text": "Typed "],
            ["type": "rcDictation", "text": "spoken", "uploadId": first.uploadId, "sha256": first.sha256],
        ])
        #expect(decoded.wireInput(supportsAudio: false) == [.text(text: "Typed spoken", textElements: [])])
        let recovered = decoded.restoreDictations(in: draft.content)
        #expect(recovered.content.recordings.map(\.clip) == [.uploaded(first)])
        #expect(recovered.dispatchParts().map(\.text) == ["Typed ", "spoken"])
        let legacy = try JSONDecoder().decode(ConversationInput.self, from: Data(#""Legacy prompt""#.utf8))
        #expect(legacy.parts == [.text(text: "Legacy prompt", textElements: [])])
        #expect(try JSONDecoder().decode(String.self, from: JSONEncoder().encode(legacy)) == "Legacy prompt")
    }

    @Test func aTextOnlyModelUsesDictationTextQuietlyUnlessTheAudioWasLost() {
        let eligible = ComposerDictationClip.uploaded(first)
        let lost = ComposerDictationClip.unavailable("The recording could not be saved for sending.")
        #expect(eligible.sendAction(for: .text, gatewaySupportsAudio: true, limitReached: false) == .transcript(reason: nil))
        #expect(lost.sendAction(for: .text, gatewaySupportsAudio: true, limitReached: false)
            == .transcript(reason: "The recording could not be saved for sending."))
        #expect(eligible.sendAction(for: .direct, gatewaySupportsAudio: true, limitReached: true)
            == .transcript(reason: ConversationInput.dictationLimitReason))
        #expect(eligible.sendAction(for: .direct, gatewaySupportsAudio: false, limitReached: false)
            == .transcript(reason: "Audio input is unavailable for this destination."))
    }

    @Test func tooManyRecordingsBecomeTextWithinTheSharedPartLimit() {
        let parts = (0..<65).flatMap { ordinal -> [CodexAppServerV2.UserInput] in
            [.text(text: " typed ", textElements: []), .dictation(text: "clip \(ordinal)", reference: first)]
        } + [.text(text: " footer", textElements: [])]
        let compacted = ConversationInput.compacting(parts)
        #expect(compacted.overflow == [63, 64])
        #expect(compacted.input.parts.count == 127)
        #expect(compacted.input.text == parts.compactMap(\.displayText).joined())
        #expect(compacted.input.parts.last == .text(text: " typed clip 63 typed clip 64 footer", textElements: []))
    }

    @Test func restoringFilteredTextLeavesIndependentAudioInPlace() {
        let doc = ComposerDocument(content: .init(runs: [])) {}
        doc.edit(.dictation("Kept", everyone: "Kept both"))
        doc.edit(.dictation("Clip", clip: .uploaded(first)))
        doc.restoreEveryone()
        #expect(doc.content.expandedText == "Kept both Clip")
        #expect(doc.fragment.dispatchParts().compactMap(\.clip) == [.uploaded(first)])
        #expect(doc.fragment.dispatchParts().last?.text == "Clip")
    }
}
