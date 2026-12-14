#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation

@MainActor
protocol ComposerNativeTextEditor: AnyObject {
    var composerSelection: NSRange { get set }
    var isComposing: Bool { get }
    var isEditable: Bool { get set }
    var composerFontSize: CGFloat { get }
    var composerAttributes: [NSAttributedString.Key: Any] { get }
    var composerTheme: AppThemeStore { get }
    func replaceComposerCharacters(in range: NSRange, with text: NSAttributedString, resetsUndo: Bool)
    func finishComposition()
}

@MainActor
final class ComposerEditorSession {
    let document: ComposerDocument
    private let theme: AppThemeStore
    private let fontSize: CGFloat
    private(set) lazy var graph = ComposerTextGraph(document: document, theme: theme, fontSize: fontSize)
    private weak var editor: (any ComposerNativeTextEditor)?
    private var token: UUID?
    private var pendingTypography = false
    private var preparedFontSize: CGFloat?

    init(document: ComposerDocument, theme: AppThemeStore, fontSize: CGFloat) {
        self.document = document
        self.theme = theme
        self.fontSize = fontSize
    }

    func connect(_ editor: any ComposerNativeTextEditor) {
        self.editor = editor
        token = document.mount(graph.storage, editor: { [weak self] request in
            guard let self else { request.complete(.failure(CancellationError())); return }
            perform(request)
        }, select: { [weak editor] selection in editor?.composerSelection = selection },
        isComposing: { [weak editor] in editor?.isComposing == true }, onRetire: { [weak editor] in
            editor?.finishComposition()
            editor?.isEditable = false
        })
        prepareAttachments()
    }

    func disconnect() {
        editor?.finishComposition()
        document.editorStateChanged()
        if let token { document.unmount(token) }
        token = nil
        editor = nil
    }

    func activate() {
        guard let token, let editor else { return }
        document.activate(token)
        document.select(editor.composerSelection, in: token)
    }

    func prepareAttachments() {
        guard let editor else { return }
        guard preparedFontSize != editor.composerFontSize else { return }
        guard !document.isComposing else { pendingTypography = true; return }
        pendingTypography = false
        let storage = graph.storage
        storage.beginEditing()
        storage.addAttributes(textAttributes(of: editor), range: NSRange(location: 0, length: storage.length))
        storage.enumerateAttribute(ComposerDocument.pastedTextKey, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let entry = (value as? any PastedTextReferencing)?.pastedText else { return }
            if let existing = storage.attribute(.attachment, at: range.location, effectiveRange: nil) as? InlinePastedTextAttachment,
               existing.fontSize == editor.composerFontSize { return }
            storage.addAttribute(.attachment, value: InlinePastedTextAttachment(entry: entry, title: InlineMessageContent.title(for: entry.text),
                fontSize: editor.composerFontSize, theme: editor.composerTheme), range: range)
        }
        storage.endEditing()
        preparedFontSize = editor.composerFontSize
    }

    func flushPending() {
        document.editorStateChanged()
        if pendingTypography { prepareAttachments() }
    }

    private func textAttributes(of editor: any ComposerNativeTextEditor) -> [NSAttributedString.Key: Any] {
        var attributes = editor.composerAttributes
        attributes.removeValue(forKey: ComposerDocument.recordingKey)
        return attributes
    }

    private func perform(_ request: ComposerDocument.Request) {
        guard let editor else { request.complete(.failure(CancellationError())); return }
        guard let (range, content) = document.replacement(for: request.edit) else {
            request.complete(.success(()))
            return
        }
        let text = inlinePastedText(content, titles: [:], attributes: textAttributes(of: editor),
            fontSize: editor.composerFontSize, theme: editor.composerTheme)
        let resetsUndo: Bool
        switch request.edit {
        case .replaceAll, .insertRecording, .removeRecording, .convertRecording:
            resetsUndo = true
        default:
            resetsUndo = false
        }
        editor.replaceComposerCharacters(in: range, with: text, resetsUndo: resetsUndo)
        document.didApply(request.edit, range: range, content: content)
        activate()
        request.complete(.success(()))
    }
}
