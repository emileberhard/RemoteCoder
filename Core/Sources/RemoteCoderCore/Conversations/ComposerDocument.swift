import Foundation
import Observation

@MainActor
protocol PastedTextReferencing: AnyObject {
    var pastedText: PastedTextPromptBlock.Entry { get }
}

@MainActor
private final class PastedTextReference: NSObject, PastedTextReferencing {
    let pastedText: PastedTextPromptBlock.Entry
    init(_ entry: PastedTextPromptBlock.Entry) { pastedText = entry }
}

@MainActor
@Observable
final class ComposerDocument {
    enum Edit {
        case replace(NSRange, ComposerDocumentContent)
        case replaceAll(ComposerDocumentContent)
        case insert(ComposerDocumentContent)
        case append(ComposerDocumentContent)
        case prepend(ComposerDocumentContent)
        case appendParagraph(ComposerDocumentContent)
        case dictation(String, everyone: String? = nil, clip: ComposerDictationClip? = nil)
        case insertRecording(ComposerRecordingSpan)
        case removeRecording(UUID)
        case convertRecording(UUID, toEveryone: Bool)
        case restorePrefix(ComposerDocumentFragment)
        case restoreParagraph(ComposerDocumentFragment)
        case updatePaste(UUID, String)
    }

    struct Request {
        let id: UUID
        let edit: Edit
        let complete: (Result<Void, any Error>) -> Void
    }

    enum EditError: LocalizedError {
        case pendingLimit
        case changedRange
        var errorDescription: String? {
            switch self {
            case .pendingLimit: "Finish the current text input before adding more input."
            case .changedRange: "The selected text changed before the edit could be applied. Try the edit again."
            }
        }
    }

    private(set) var errorMessage: String?
    private(set) var isRetired = false
    static let pastedTextKey = NSAttributedString.Key("NSAttachment")
    static let messageControlText = "◉"
    static let recordingKey = NSAttributedString.Key("RemoteCoderComposerRecording")
    let id = UUID()
    @ObservationIgnored let undoManager: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 100
        manager.runLoopModes = [.common]
        return manager
    }()
    private(set) var revision = 0
    private(set) var dictationRestores: [ComposerDictationRestore] = []
    @ObservationIgnored private(set) var buffer: NSMutableAttributedString
    @ObservationIgnored var selection = NSRange(location: 0, length: 0)
    private struct MountedEditor {
        let perform: (Request) -> Void
        let select: (NSRange) -> Void
        let isComposing: () -> Bool
        let retire: () -> Void
    }
    @ObservationIgnored private var editors: [UUID: MountedEditor] = [:]
    @ObservationIgnored private var pending: [(request: Request, revision: Int)] = []
    @ObservationIgnored private var queuedPastes: [@MainActor () async -> Void] = []
    private var pasteTask: Task<Void, Never>?
    var isPasting: Bool { pasteTask != nil }
    private var lastComposing = false
    @ObservationIgnored private var activeEditor: UUID?
    @ObservationIgnored private var nonWhitespaceCount: Int
    @ObservationIgnored private var firstContentLocation: Int?
    @ObservationIgnored private let onChange: () -> Void

    init(content: ComposerDocumentContent, dictationRestores: [ComposerDictationRestore] = [], onChange: @escaping () -> Void) {
        buffer = Self.attributed(content)
        nonWhitespaceCount = Self.contentCount(buffer.string)
        firstContentLocation = Self.firstContent(in: buffer.string)
        self.onChange = onChange
        self.dictationRestores = dictationRestores
        updateContentState()
    }

    private(set) var isEmpty = true
    private(set) var hasContent = false
    private(set) var hasEditableContent = false
    private(set) var recordings: [ComposerRecordingSpan] = []
    private(set) var controlText = ""
    var length: Int { _ = revision; return buffer.length }
    var isComposing: Bool { _ = lastComposing; return editors.values.contains { $0.isComposing() } }

    private func updateContentState() {
        var spans: [ComposerRecordingSpan] = []
        buffer.enumerateAttribute(Self.recordingKey, in: NSRange(location: 0, length: buffer.length)) { value, _, _ in
            if let span = value as? ComposerRecordingSpan { spans.append(span) }
        }
        recordings = spans
        isEmpty = buffer.length == 0
        hasContent = nonWhitespaceCount > 0
        hasEditableContent = nonWhitespaceCount > spans.count
        controlText = currentControlText
    }

    func isTextEditable(in range: NSRange) -> Bool {
        guard range.length > 0 else { return true }
        guard range.location >= 0, range.location <= buffer.length, range.length <= buffer.length - range.location else { return false }
        var allowed = true
        buffer.enumerateAttribute(Self.recordingKey, in: range) { value, _, stop in
            if value != nil { allowed = false; stop.pointee = true }
        }
        return allowed
    }

    private var insertionSelection: NSRange {
        let selection = clampedSelection
        return isTextEditable(in: selection) ? selection : NSRange(location: NSMaxRange(selection), length: 0)
    }

    private var currentControlText: String {
        guard hasContent, let start = firstContentLocation else { return "" }
        guard recordings.isEmpty,
              buffer.attributedSubstring(from: NSRange(location: start, length: 1)).string == "/" else { return Self.messageControlText }
        let length = min(buffer.length - start, 128)
        var text = buffer.attributedSubstring(from: NSRange(location: start, length: length)).string
        if nonWhitespaceCount > Self.contentCount(text) { text += " …" }
        return text
    }

    var content: ComposerDocumentContent {
        _ = revision
        return content(in: NSRange(location: 0, length: buffer.length))
    }

    func content(in range: NSRange) -> ComposerDocumentContent {
        Self.content(in: buffer, range: range)
    }

    static func content(in buffer: NSAttributedString, range: NSRange) -> ComposerDocumentContent {
        var runs: [ComposerDocumentContent.Run] = []
        buffer.enumerateAttribute(recordingKey, in: range) { recording, range, _ in
            if let recording = recording as? ComposerRecordingSpan {
                runs.append(.recording(recording))
                return
            }
            buffer.enumerateAttribute(pastedTextKey, in: range) { value, span, _ in
                if let entry = (value as? any PastedTextReferencing)?.pastedText {
                    runs.append(.paste(entry))
                } else if span.length > 0 {
                    runs.append(.text(buffer.attributedSubstring(from: span).string))
                }
            }
        }
        return ComposerDocumentContent(runs: runs)
    }

    func mount(_ storage: NSMutableAttributedString, editor: @escaping (Request) -> Void, select: @escaping (NSRange) -> Void,
               isComposing: @escaping () -> Bool, onRetire: @escaping () -> Void) -> UUID? {
        guard !isRetired else { onRetire(); return nil }
        precondition(editors.isEmpty || buffer === storage)
        buffer = storage
        let token = UUID()
        editors[token] = MountedEditor(perform: editor, select: select, isComposing: isComposing, retire: onRetire)
        if activeEditor == nil { activeEditor = token }
        select(clampedSelection)
        return token
    }

    func activate(_ editor: UUID) {
        guard activeEditor != editor, let mounted = editors[editor] else { return }
        activeEditor = editor
        mounted.select(clampedSelection)
    }

    func select(_ selection: NSRange, in editor: UUID) {
        guard activeEditor == editor else { return }
        self.selection = selection
    }

    private var clampedSelection: NSRange {
        let location = min(selection.location, buffer.length)
        return NSRange(location: location, length: min(selection.length, buffer.length - location))
    }

    func unmount(_ editor: UUID) {
        editors.removeValue(forKey: editor)
        if activeEditor == editor {
            activeEditor = editors.keys.first
            if let next = activeEditor { editors[next]?.select(clampedSelection) }
        }
        if editors.isEmpty {
            buffer = Self.attributed(content)
            undoManager.removeAllActions()
        }
        editorStateChanged()
    }

    func edit(_ edit: Edit) {
        guard !isRetired else { errorMessage = ComposerDraftPersistence.Failure.retired.localizedDescription; return }
        perform(Request(id: UUID(), edit: edit) { [weak self] result in
            if case .failure(let error) = result { self?.errorMessage = error.localizedDescription }
            else { self?.errorMessage = nil }
        })
    }

    func restore(_ fragment: ComposerDocumentFragment, then restored: @escaping (Bool) -> Void) {
        guard !isRetired else {
            errorMessage = ComposerDraftPersistence.Failure.retired.localizedDescription
            restored(false)
            return
        }
        perform(Request(id: UUID(), edit: .restorePrefix(fragment)) { [weak self] result in
            switch result {
            case .success: self?.errorMessage = nil; restored(true)
            case .failure(let error): self?.errorMessage = error.localizedDescription; restored(false)
            }
        })
    }

    func apply(_ edit: Edit, applied: @escaping () -> Void = {}) async throws {
        try Task.checkCancellation()
        guard !isRetired else { throw ComposerDraftPersistence.Failure.retired }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                perform(Request(id: id, edit: edit) { result in
                    if case .success = result { applied() }
                    continuation.resume(with: result)
                })
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let index = pending.firstIndex(where: { $0.request.id == id }) else { return }
                pending.remove(at: index).request.complete(.failure(CancellationError()))
            }
        }
    }

    func enqueuePaste(_ load: @escaping @MainActor () async -> Void) {
        guard !isRetired else { return }
        guard queuedPastes.count < 16 else {
            errorMessage = EditError.pendingLimit.localizedDescription
            return
        }
        queuedPastes.append(load)
        guard pasteTask == nil else { return }
        pasteTask = Task { [weak self] in
            guard let self else { return }
            defer { pasteTask = nil }
            while !queuedPastes.isEmpty && !Task.isCancelled {
                await queuedPastes.removeFirst()()
            }
        }
    }

    func retire() {
        guard !isRetired else { return }
        isRetired = true
        pasteTask?.cancel()
        queuedPastes.removeAll()
        for editor in Array(editors.values) { editor.retire() }
        buffer = Self.attributed(content)
        editors.removeAll()
        activeEditor = nil
        undoManager.removeAllActions()
        editorStateChanged()
    }

    private func perform(_ request: Request) {
        if isComposing {
            guard pending.count < 16 else { request.complete(.failure(EditError.pendingLimit)); return }
            pending.append((request, revision))
            return
        }
        if let activeEditor, let editor = editors[activeEditor] {
            editor.perform(request)
            return
        }
        guard let (range, replacement) = replacement(for: request.edit) else {
            request.complete(.success(()))
            return
        }
        let removed = buffer.attributedSubstring(from: range).string
        let inserted = Self.attributed(replacement)
        buffer.replaceCharacters(in: range, with: inserted)
        changedCharacters(in: range, removed: removed, inserted: inserted.string)
        didApply(request.edit, range: range, content: replacement)
        selection = NSRange(location: range.location + inserted.length, length: 0)
        request.complete(.success(()))
    }

    func editorStateChanged() {
        let composing = isComposing
        guard composing != lastComposing || (!composing && !pending.isEmpty) else { return }
        lastComposing = composing
        revision += 1
        guard !composing else { return }
        let requests = pending
        pending.removeAll()
        for (request, expectedRevision) in requests {
            if case .replace = request.edit, expectedRevision + 1 != revision {
                request.complete(.failure(EditError.changedRange))
            } else { perform(request) }
        }
    }

    func replacement(for edit: Edit) -> (NSRange, ComposerDocumentContent)? {
        switch edit {
        case .replaceAll(let content):
            return (NSRange(location: 0, length: buffer.length), content)
        case .replace(let range, let content):
            precondition(range.location >= 0 && range.length >= 0 && NSMaxRange(range) <= buffer.length)
            guard isTextEditable(in: range) else { return nil }
            return (range, content)
        case .insert(let content):
            return (insertionSelection, content)
        case .append(let content):
            return (NSRange(location: buffer.length, length: 0), content)
        case .restorePrefix(let fragment):
            return replacement(for: .prepend(fragment.content))
        case .restoreParagraph(let fragment):
            return replacement(for: .appendParagraph(fragment.content))
        case .prepend(let content):
            guard !content.runs.isEmpty else { return nil }
            return (NSRange(location: 0, length: 0), .init(runs: content.runs + (buffer.length == 0 ? [] : [.text("\n")])))
        case .appendParagraph(let content):
            let restored = content.avoidingPasteIDs(Set(self.content.pasted.map(\.id)))
            guard !restored.runs.isEmpty else { return nil }
            guard nonWhitespaceCount > 0 else { return (NSRange(location: 0, length: buffer.length), restored) }
            return (NSRange(location: buffer.length, length: 0), .init(runs: [.text("\n\n")] + restored.runs))
        case .dictation(let text, _, _):
            return dictatedInsertion(.text(text), at: insertionSelection)
        case .insertRecording(let span):
            return dictatedInsertion(.recording(span), at: NSRange(location: NSMaxRange(clampedSelection), length: 0))
        case .removeRecording(let id):
            return recording(at: id).map { ($0.range, .init(runs: [])) }
        case .convertRecording(let id, let toEveryone):
            guard let (range, span) = recording(at: id),
                  let text = toEveryone ? span.everyone : span.transcript else { return nil }
            return (range, .init(runs: [.text(text)]))
        case .updatePaste(let id, let text):
            var found: NSRange?
            buffer.enumerateAttribute(Self.pastedTextKey, in: NSRange(location: 0, length: buffer.length)) { value, range, stop in
                guard ((value as? any PastedTextReferencing)?.pastedText)?.id == id else { return }
                found = range
                stop.pointee = true
            }
            guard let found else { return nil }
            let runs: [ComposerDocumentContent.Run] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? [] : [.paste(.init(id: id, text: text))]
            return (found, .init(runs: runs))
        }
    }

    private func recording(at id: UUID) -> (range: NSRange, span: ComposerRecordingSpan)? {
        var found: (NSRange, ComposerRecordingSpan)?
        buffer.enumerateAttribute(Self.recordingKey, in: NSRange(location: 0, length: buffer.length)) { value, range, stop in
            guard let span = value as? ComposerRecordingSpan, span.id == id else { return }
            found = (range, span)
            stop.pointee = true
        }
        return found
    }

    private func dictatedInsertion(_ run: ComposerDocumentContent.Run, at selection: NSRange) -> (NSRange, ComposerDocumentContent) {
        let text = buffer.string as NSString
        let before = selection.location > 0 ? text.substring(with: NSRange(location: selection.location - 1, length: 1)) : ""
        let after = NSMaxRange(selection) < text.length ? text.substring(with: NSRange(location: NSMaxRange(selection), length: 1)) : ""
        let suffix = after.isEmpty || after.first?.isWhitespace == true ? "" : " "
        return (selection, .init(runs: [.text(dictationPrefix(before: before)), run, .text(suffix)]))
    }

    func changedCharacters(in range: NSRange, removed: String, inserted: String) {
        if !dictationRestores.isEmpty {
            dictationRestores = dictationRestores.compactMap { current in
                var restore = current
                let end = restore.location + restore.length
                if NSMaxRange(range) <= restore.location {
                    restore.location += (inserted as NSString).length - range.length
                } else if range.location < end {
                    if let clip = restore.clip {
                        AppLogger(category: "ComposerDrafts").notice("dictation range removed clip=\(clip.diagnosticID) cleared=\(buffer.length == 0)")
                    }
                    return nil
                }
                return restore
            }
        }
        nonWhitespaceCount += Self.contentCount(inserted) - Self.contentCount(removed)
        updateFirstContent(in: range, inserted: inserted)
        selection.location = min(selection.location, buffer.length)
        selection.length = min(selection.length, buffer.length - selection.location)
        changed()
    }

    func didApply(_ edit: Edit, range: NSRange, content: ComposerDocumentContent) {
        let restores: [ComposerDictationRestore]
        switch edit {
        case .restorePrefix(let fragment):
            restores = fragment.dictations.map { $0.shifted(by: range.location) }
        case .restoreParagraph(let fragment):
            let prefixLength = content.editorLength - fragment.content.editorLength
            restores = fragment.dictations.map { $0.shifted(by: range.location + prefixLength) }
        case .dictation(let text, let everyone, let clip):
            guard everyone != nil || clip != nil else { return }
            restores = [dictationRange(text, range: range, everyone: everyone?.trimmingCharacters(in: .whitespacesAndNewlines), clip: clip)]
        default: return
        }
        guard !restores.isEmpty else { return }
        dictationRestores.append(contentsOf: restores)
        changed()
    }

    func restoreDictations(_ saved: [ComposerDictationRestore], available: [ComposerDictationRestore]) {
        let restored = saved.compactMap { entry -> ComposerDictationRestore? in
            var entry = entry
            if !available.contains(where: { $0.clip == entry.clip }) { entry.clip = nil }
            return entry.everyone == nil && entry.clip == nil ? nil : entry
        }
        guard restored != dictationRestores else { return }
        dictationRestores = restored
        changed()
    }

    private func dictationRange(_ text: String, range: NSRange, everyone: String?,
                                clip: ComposerDictationClip?) -> ComposerDictationRestore {
        let before = range.location > 0 ? (buffer.string as NSString).substring(with: NSRange(location: range.location - 1, length: 1)) : ""
        let location = range.location + dictationPrefix(before: before).utf16.count
        return ComposerDictationRestore(location: location, length: text.utf16.count, everyone: everyone, clip: clip)
    }

    private func dictationPrefix(before: String) -> String {
        before.isEmpty || before.last?.isWhitespace == true ? "" : " "
    }

    func restoreEveryone() {
        guard !isRetired, !isComposing else { return }
        let restores = dictationRestores.filter { $0.everyone != nil }.sorted { $0.location > $1.location }
        for restore in restores where restore.location >= 0 && restore.end <= buffer.length {
            guard let everyone = restore.everyone else { continue }
            edit(.replace(NSRange(location: restore.location, length: restore.length), .init(runs: [.text(everyone)])))
        }
    }

    var fragment: ComposerDocumentFragment {
        .init(content: content, dictations: dictationRestores)
    }

    private func updateFirstContent(in range: NSRange, inserted: String) {
        if let first = firstContentLocation, first < range.location { return }
        let insertedLength = (inserted as NSString).length
        let insertedStart = Self.firstContent(in: inserted).map { $0 + range.location }
        if let first = firstContentLocation, first >= NSMaxRange(range) {
            firstContentLocation = min(first + insertedLength - range.length, insertedStart ?? .max)
        } else {
            firstContentLocation = insertedStart ?? Self.firstContent(in: buffer.string, after: range.location + insertedLength)
        }
    }

    func changedInlineAttributes() { changed() }

    private func changed() {
        updateContentState()
        revision += 1
        onChange()
    }

    static func attributed(_ content: ComposerDocumentContent) -> NSMutableAttributedString {
        let result = NSMutableAttributedString(string: "")
        for run in content.runs {
            switch run {
            case .text(let text): result.append(NSAttributedString(string: text))
            case .recording(let span):
                result.append(NSAttributedString(string: "◉", attributes: [recordingKey: span]))
            case .paste(let entry):
                result.append(NSAttributedString(string: "\u{FFFC}", attributes: [pastedTextKey: PastedTextReference(entry)]))
            }
        }
        return result
    }

    private static func contentCount(_ text: String) -> Int {
        text.unicodeScalars.count(where: { !CharacterSet.whitespacesAndNewlines.contains($0) })
    }

    private static func firstContent(in text: String, after start: Int = 0) -> Int? {
        let text = text as NSString
        let found = text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, range: NSRange(location: start, length: text.length - start))
        return found.location == NSNotFound ? nil : found.location
    }
}
