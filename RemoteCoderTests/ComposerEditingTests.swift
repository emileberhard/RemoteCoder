import Foundation
import SwiftUI
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import RemoteCoder

@MainActor
@Suite(.serialized)
struct ComposerEditingTests {
    @Test func plainRepresentableDocumentsFrameworkRetention() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let graph = try await releaseControlGraph(scene: scene)
        let released = await waitUntil(timeout: .seconds(5)) { graph.isReleased }
        FileHandle.standardError.write(Data("UIKit baseline text graph released: \(released)\n".utf8))
    }

    private func releaseControlGraph(scene: UIWindowScene) async throws -> WeakGraph {
        let hosted = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: AnyView(PlainTextControl()))
        hosted.show(controller)
        defer { hosted.close() }
        let graph = try await captureControlGraph(controller)
        unmount(controller, from: hosted)
        return graph
    }

    private func captureControlGraph(_ controller: UIHostingController<AnyView>) async throws -> WeakGraph {
        for _ in 0..<20 {
            await layout(controller.view)
            if let view = findTextView(controller.view) {
                #expect(view.becomeFirstResponder())
                view.insertText("plain edit")
                return WeakGraph(view: view, manager: try #require(view.textLayoutManager),
                    content: try #require(view.textLayoutManager?.textContentManager as? NSTextContentStorage))
            }
        }
        throw CocoaError(.coderInvalidValue)
    }

    @Test func unmountReleasesComposerOwnershipAndClearsUndoTargets() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let owners = try await releaseComposerOwnership(scene: scene)
        #expect(await waitUntil(timeout: .seconds(5)) { owners.isReleased })
    }

    @Test func repeatedDraftMountsKeepUIKitRetentionBounded() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var owners: [WeakOwnership] = []
        for _ in 0..<10 {
            owners.append(try await releaseComposerOwnership(scene: scene))
        }
        let bounded = await waitUntil(timeout: .seconds(5)) {
            owners.allSatisfy { $0.isReleased } && owners.count(where: { $0.view != nil }) <= 1
        }
        let views = owners.count(where: { $0.view != nil })
        FileHandle.standardError.write(Data("UIKit repeated mounts: \(views) of 10 native views retained\n".utf8))
        let allReleased = owners.allSatisfy { $0.isReleased }
        #expect(bounded)
        #expect(allReleased)
        #expect(views <= 1)
    }

    private func releaseComposerOwnership(scene: UIWindowScene) async throws -> WeakOwnership {
        let document = ComposerDocument(content: .init(runs: [.text("before "), .paste(.init(id: UUID(), text: "paste")), .text(" after")]), onChange: {})
        let owners = try await releaseComposerGraph(scene: scene, document: document)
        #expect(await waitUntil(timeout: .seconds(5)) {
            !(document.buffer is NSTextStorage) && !document.undoManager.canUndo
        })
        return owners
    }

    private func releaseComposerGraph(scene: UIWindowScene, document: ComposerDocument) async throws -> WeakOwnership {
        let hosted = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: AnyView(ComposerFixture(document: document).environment(AppThemeStore())))
        hosted.show(controller)
        defer { hosted.close() }
        let owners = try await captureMountedOwnership(controller: controller, document: document)
        #expect(document.undoManager.canUndo)
        unmount(controller, from: hosted)
        return owners
    }

    private func unmount(_ controller: UIHostingController<AnyView>, from hosted: HostedWindow) {
        autoreleasepool {
            findTextView(controller.view)?.resignFirstResponder()
            controller.rootView = AnyView(EmptyView())
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            controller.view.removeFromSuperview()
            hosted.close()
        }
    }

    private func captureMountedOwnership(controller: UIHostingController<AnyView>, document: ComposerDocument) async throws -> WeakOwnership {
        for _ in 0..<20 {
            await layout(controller.view)
            if let view = findTextView(controller.view) {
                #expect(view.becomeFirstResponder())
                view.selectedRange = NSRange(location: 8, length: 0)
                let id = try #require(document.content.pasted.first?.id)
                document.edit(.updatePaste(id, "edited"))
                let reference = try #require(Mirror(reflecting: view).children.first { $0.label == "composer" })
                let coordinator = try #require(Mirror(reflecting: reference.value).children.first?.value as AnyObject?)
                let undoTarget = NSObject()
                document.undoManager.registerUndo(withTarget: undoTarget) { _ in }
                return WeakOwnership(view: view, document: document, coordinator: coordinator, undoTarget: undoTarget)
            }
        }
        throw CocoaError(.coderInvalidValue)
    }

    private final class WeakOwnership {
        weak var view: UITextView?
        weak var document: ComposerDocument?
        weak var coordinator: AnyObject?
        weak var undoTarget: NSObject?
        init(view: UITextView, document: ComposerDocument, coordinator: AnyObject, undoTarget: NSObject) {
            self.view = view
            self.document = document
            self.coordinator = coordinator
            self.undoTarget = undoTarget
        }
        var isReleased: Bool { document == nil && coordinator == nil && undoTarget == nil }
    }

    @Test func attachmentProviderAndItsButtonDoNotRetainTheAttachment() async throws {
        let references = try releaseProvider()
        #expect(await waitUntil(timeout: .seconds(5)) { references.allSatisfy { $0.value == nil } })
    }

    private func releaseProvider() throws -> [WeakObject] {
        try autoreleasepool {
            let content = NSTextContentStorage()
            content.textStorage = NSTextStorage(string: "\u{FFFC}")
            let attachment = InlinePastedTextAttachment(entry: .init(id: UUID(), text: "pasted body"), title: "paste", fontSize: 17, theme: AppThemeStore())
            let provider = try #require(attachment.viewProvider(for: nil, location: content.documentRange.location, textContainer: nil))
            provider.loadView()
            return [WeakObject(attachment), WeakObject(provider)]
        }
    }

    private final class WeakObject {
        weak var value: AnyObject?
        init(_ value: AnyObject) { self.value = value }
    }

    private final class WeakGraph {
        weak var view: UITextView?
        weak var manager: NSTextLayoutManager?
        weak var content: NSTextContentStorage?
        init(view: UITextView, manager: NSTextLayoutManager, content: NSTextContentStorage) {
            self.view = view
            self.manager = manager
            self.content = content
        }
        var isReleased: Bool { view == nil && manager == nil && content == nil }
    }

    @Test func keyboardPasteImportsEachItemOnceAndReportsUnreadableContent() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.selectedScreen)
        try #require(await screen.prepareDraft())
        let document = try #require(screen.composerDocument)
        let recording = Data("recording".utf8)
        let memo = NSItemProvider()
        memo.suggestedName = "Recording 2.0"
        memo.registerDataRepresentation(for: .fileURL) { completion in
            completion(URL(filePath: "/other/container/voice.m4a").dataRepresentation, nil)
            return nil
        }
        memo.registerDataRepresentation(for: try #require(UTType(filenameExtension: "m4a"))) { completion in
            completion(recording, nil)
            return nil
        }
        memo.registerDataRepresentation(for: .png) { completion in
            completion(Data("preview".utf8), nil)
            return nil
        }
        let pdf = NSItemProvider()
        pdf.suggestedName = "Report.pdf"
        pdf.registerDataRepresentation(for: .pdf) { completion in
            completion(Data("%PDF".utf8), nil)
            return nil
        }
        let link = try #require(URL(string: "https://example.org/"))
        try await withComposer(document, attach: { _ = screen.attachPastedContent($0) }) { view in
            let items = [memo, pdf, NSItemProvider(object: "  Note" as NSString),
                         NSItemProvider(object: link as NSURL), NSItemProvider()]
            #expect(view.canPaste(items))
            view.paste(itemProviders: items)
            #expect(screen.isStagingFiles)
            #expect(screen.alert != nil)
            try #require(await waitUntil { !screen.isStagingFiles && document.hasContent })
            let files = screen.composerAttachments.compactMap(\.file)
            #expect(files.map(\.name) == ["Recording 2.0.m4a", "Report.pdf"])
            let file = try #require(files.first)
            let url = try #require(screen.target.fileImports.stagedCopy(of: file))
            #expect(try Data(contentsOf: url) == recording)
            #expect(document.content.expandedText == "  Note\nhttps://example.org/")
        }
    }

    @Test func repeatedPastesPreserveRichTextAndTypedDocuments() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.selectedScreen)
        try #require(await screen.prepareDraft())
        let document = try #require(screen.composerDocument)
        let board = UIPasteboard.general
        let saved = board.items
        defer { board.items = saved }
        board.string = "One"
        let selection = NSItemProvider()
        selection.registerDataRepresentation(for: .webArchive) { completion in
            completion(Data("web archive".utf8), nil)
            return nil
        }
        selection.registerDataRepresentation(for: .utf8PlainText) { completion in
            completion(Data("Two".utf8), nil)
            return nil
        }
        let source = NSItemProvider()
        source.suggestedName = "example.swift"
        source.registerDataRepresentation(for: .swiftSource) { completion in
            completion(Data("let value = 1".utf8), nil)
            return nil
        }
        try await withComposer(document, attach: { _ = screen.attachPastedContent($0) }) { view in
            #expect(view.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
            view.paste(nil)
            view.paste(itemProviders: [selection, source])
            #expect(screen.composerSendState == .blocked)
            try #require(await waitUntil { !document.isPasting && !screen.isStagingFiles })
            #expect(document.content.expandedText == "OneTwo")
            #expect(screen.composerAttachments.compactMap { $0.file?.name } == ["example.swift"])
            view.isEditable = false
            #expect(!view.canPaste([source]))
            view.paste(itemProviders: [source])
            #expect(!screen.isStagingFiles)
        }
    }

    @Test func fileURLPasteBorrowsTheFileEvenWhenAWebLinkComesFirst() async throws {
        let source = try DeferredImportFile.scratchFile(named: "receipt.pdf", containing: Data("receipt".utf8))
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let provider = NSItemProvider()
        provider.registerDataRepresentation(for: .url) { completion in
            completion(Data("https://example.org/".utf8), nil)
            return nil
        }
        provider.registerDataRepresentation(for: .fileURL) { completion in
            completion(source.dataRepresentation, nil)
            return nil
        }
        let paste = Pasteboard.Content([provider])
        #expect(paste.text.isEmpty)
        let file = try #require(paste.files.first)
        #expect(try await file.load() == source)
    }

    @Test func clipboardMenuImportsCopiedFilesAndKeepsLongTextAsAChip() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.selectedScreen)
        try #require(await screen.prepareDraft())
        let board = UIPasteboard.general
        let saved = board.items
        defer { board.items = saved }
        let bytes = Data("archive".utf8)
        board.setData(bytes, forPasteboardType: UTType.zip.identifier)
        #expect(screen.handlePasteFromClipboard(Pasteboard.composerPaste()))
        try #require(await waitUntil { !screen.isStagingFiles })
        let file = try #require(screen.composerAttachments.first?.file)
        let url = try #require(screen.target.fileImports.stagedCopy(of: file))
        #expect(try Data(contentsOf: url) == bytes)
        let text = String(repeating: "line\n", count: 310)
        board.string = text
        _ = screen.handlePasteFromClipboard(Pasteboard.composerPaste())
        #expect(await waitUntil { screen.composerDocument?.content.pasted.first?.text == text })
    }

    @Test func inlinePasteSelectionCopyDeleteAndViewerEditShareNativeUndo() async throws {
        let document = ComposerDocument(content: .init(runs: [.text("before after")]), onChange: {})
        try await withComposer(document) { view in
            view.selectedRange = NSRange(location: 7, length: 0)
            let id = UUID()
            document.edit(.insert(.init(runs: [.paste(.init(id: id, text: "full pasted content"))])))
            await layout(view)
            #expect(document.buffer === view.textStorage)
            #expect(view.text == "before \u{FFFC}after")
            #expect(document.content.expandedText == "before full pasted contentafter")
            document.edit(.updatePaste(id, "edited pasted content"))
            await layout(view)
            #expect(document.content.pasted.first?.text == "edited pasted content")
            view.undoManager?.undo()
            await layout(view)
            #expect(document.content.pasted.first == .init(id: id, text: "full pasted content"))
            view.undoManager?.redo()
            await layout(view)
            #expect(document.content.pasted.first == .init(id: id, text: "edited pasted content"))
            let clipboard = UIPasteboard.general.items
            defer { UIPasteboard.general.items = clipboard }
            view.selectedRange = NSRange(location: 0, length: view.textStorage.length)
            view.copy(nil)
            #expect(UIPasteboard.general.string == "before edited pasted contentafter")
            view.selectedRange = NSRange(location: 8, length: 0)
            view.deleteBackward()
            await layout(view)
            #expect(document.content.pasted.isEmpty)
            #expect(view.text == "before after")
            view.undoManager?.undo()
            await layout(view)
            #expect(document.content.pasted.first == .init(id: id, text: "edited pasted content"))
            view.selectedRange = NSRange(location: 8, length: 0)
            view.insertText(" typed ")
            await layout(view)
            #expect(document.content.pasted.count == 1)
            #expect(document.content.expandedText == "before edited pasted content typed after")
        }
    }

    @Test func recordingStaysAtomicInTheMountedEditorAndOffTheClipboard() async throws {
        let reference = DictationUploadReference(uploadId: "draft-clip", sha256: String(repeating: "a", count: 64))
        let span = ComposerRecordingSpan(id: UUID(), transcript: "Spoken", everyone: nil, clip: .uploaded(reference))
        let document = ComposerDocument(content: .init(runs: [.text("Before after")])) {}
        try await withComposer(document) { view in
            view.selectedRange = NSRange(location: 7, length: 0)
            document.edit(.insertRecording(span))
            let clipboard = UIPasteboard.general.items
            defer { UIPasteboard.general.items = clipboard }
            view.selectedRange = NSRange(location: 0, length: view.textStorage.length)
            view.copy(nil)
            #expect(UIPasteboard.general.string == "Before  after")
            view.cut(nil)
            view.insertText("Replacement")
            #expect(document.recordings == [span])
            #expect(document.content.expandedText == "Before Spoken after")
            view.selectedRange = NSRange(location: 8, length: 0)
            view.deleteBackward()
            #expect(document.recordings == [span])
            document.edit(.convertRecording(span.id, toEveryone: false))
            #expect(document.recordings.isEmpty)
            #expect(view.text == "Before Spoken after")
        }
    }

    @Test func retirementDrainsMarkedInputAndDetachesLateNativeEditsBeforeSaving() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "native-retirement-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComposerDraftStore(directory: directory)
        defer { await store.retire() }
        let destination = ComposerDraftStore.Destination.newChat(UUID())
        let draft = try #require(await store.draft(for: destination))
        store.setText("before ", in: draft)
        let document = store.document(for: draft)
        try await withComposer(document) { view in
            view.selectedRange = NSRange(location: view.textStorage.length, length: 0)
            view.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0))
            await layout(view)
            #expect(document.isComposing)
            store.setText("Accepted before retirement", in: draft)
            #expect(document.content.expandedText != "Accepted before retirement")
            let nativeStorage = view.textStorage
            #expect(await store.retire())
            #expect(!view.isEditable)
            #expect(document.buffer !== nativeStorage)
            nativeStorage.replaceCharacters(in: NSRange(location: 0, length: nativeStorage.length), with: "Late native edit")
            view.unmarkText()
            document.edit(.replaceAll(.init(runs: [.text("Late document edit")])))
            await layout(view)
            #expect(!view.isEditable)
            #expect(document.content.expandedText == "Accepted before retirement")
        }
        let replacement = ComposerDraftStore(directory: directory)
        defer { await replacement.retire() }
        #expect(await replacement.draft(for: destination)?.document?.content.expandedText == "Accepted before retirement")
    }

    @Test func japaneseMarkedInputDefersDictationUntilCommitAndPreservesChip() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "native-composer-\(UUID())")
        let store = ComposerDraftStore(directory: directory)
        let draft = try #require(await store.draft(for: .newChat(UUID())))
        let id = UUID()
        store.setContent(.init(runs: [.text("before "), .paste(.init(id: id, text: "paste")), .text(" after")]), in: draft)
        let document = store.document(for: draft)
        try await withComposer(document) { view in
            view.selectedRange = NSRange(location: 8, length: 0)
            view.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0))
            await layout(view)
            #expect(document.isComposing)
            let recordingID = UUID()
            let (started, continuation) = AsyncStream<Void>.makeStream()
            let dictation = Task { @MainActor in
                continuation.yield(())
                try await store.appendDictation("dictated", recordingID: recordingID, to: draft)
            }
            var iterator = started.makeAsyncIterator()
            _ = await iterator.next()
            #expect(!document.content.expandedText.contains("dictated"))
            #expect(try await !store.hasSavedReceipt(for: recordingID))
            view.unmarkText()
            try await dictation.value
            await layout(view)
            #expect(document.content.expandedText == "before pasteにほん dictated after")
            #expect(document.content.pasted.first?.id == id)
            #expect(!document.isComposing)
            #expect(await store.flush())
            #expect(try await store.hasSavedReceipt(for: recordingID))
            view.undoManager?.undo()
            await layout(view)
            #expect(!document.content.expandedText.contains("dictated"))
            #expect(document.content.pasted.first?.id == id)
        }
    }

    @Test func sentInlineLayoutKeepsMeasuredHeightAndOpensOriginalPaste() async throws {
        let id = UUID()
        let content = InlineMessageContent(.init(runs: [.text("**before** "), .paste(.init(id: id, text: "long pasted text")),
            .text(" *after* `code` [site](https://example.com)")]))
        let message = ChatMessage(role: .user, text: "**before**  *after* `code` [site](https://example.com)",
            inlineContent: content)
        var opened: UUID?
        let rendered = await Self.renderMessage(message)
        let prepared = try #require(rendered.inline)
        let view = InlineMessageUITextView(content: prepared, theme: AppThemeStore(), open: { opened = $0 })
        view.apply(content: prepared)
        let first = view.layout.measure(width: 280)
        view.frame = CGRect(origin: .zero, size: first)
        await layout(view)
        #expect(view.layout.measure(width: 280) == first)
        _ = view.layout.measure(width: 180)
        #expect(view.layout.measure(width: 280) == first)
        #expect(view.textContainer.size.width == 280)
        #expect(first.height > 0)
        #expect(!view.isEditable)
        let text = view.textStorage.string as NSString
        let bold = text.range(of: "before")
        let italic = text.range(of: "after")
        let code = text.range(of: "code")
        let link = text.range(of: "site")
        #expect((view.textStorage.attribute(.font, at: bold.location, effectiveRange: nil) as? UIFont)?.fontDescriptor.symbolicTraits.contains(.traitBold) == true)
        #expect((view.textStorage.attribute(.font, at: italic.location, effectiveRange: nil) as? UIFont)?.fontDescriptor.symbolicTraits.contains(.traitItalic) == true)
        #expect((view.textStorage.attribute(.font, at: code.location, effectiveRange: nil) as? UIFont)?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) == true)
        #expect(view.textStorage.attribute(.link, at: link.location, effectiveRange: nil) as? URL == URL(string: "https://example.com"))
        view.selectedRange = NSRange(location: 0, length: view.textStorage.length)
        view.copy(nil)
        #expect(UIPasteboard.general.string == "before long pasted text after code site")
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        var selectedText: String?
        var menuButtons: [UUID: MenuTestButtonAction] = [:]
        let controller = UIHostingController(rootView: VStack(alignment: .leading) {
            ChatBubbleMenu(message: message, rendered: rendered, onFork: nil, onEditAsFork: nil, onCountChanges: nil, deliveryActions: nil,
                onSelectText: { selectedText = $0 })
        }.buttonStyle(MenuTestButtonStyle { id, action in menuButtons[id] = action }))
        hosted.show(controller)
        defer { menuButtons.removeAll(); hosted.close() }
        for _ in 0..<20 {
            await layout(controller.view)
            if menuButtons.count >= 3 { break }
        }
        let actions = menuButtons.values.sorted { $0.frame.minY < $1.frame.minY }
        try #require(actions.count >= 3)
        UIPasteboard.general.string = "not copied"
        actions[0].trigger()
        #expect(UIPasteboard.general.string == "before long pasted text after code site")
        actions[1].trigger()
        #expect(UIPasteboard.general.string == "**before** long pasted text *after* `code` [site](https://example.com)")
        actions[2].trigger()
        #expect(selectedText == "before long pasted text after code site")
        view.openPastedText(id)
        #expect(opened == id)
        let updated = InlineMessageContent(.init(runs: [.text("*updated* "), .paste(.init(id: id, text: "new paste"))]))
        var changed = message
        changed.text = "*updated* "
        changed.inlineContent = updated
        let updatedRender = await Self.renderMessage(changed)
        view.apply(content: try #require(updatedRender.inline))
        #expect(ComposerDocument.content(in: view.textStorage, range: NSRange(location: 0, length: view.textStorage.length)).expandedText == "updated new paste")
        let resized = view.layout.measure(width: 280)
        #expect(resized.height > 0)
        #expect(view.layout.measure(width: 280) == resized)
    }

    @concurrent private static func renderMessage(_ message: ChatMessage) async -> RenderedMessage {
        var highlighting = SyntaxHighlightCache()
        return RenderedMessage.render(text: message.text, inline: message.inlineContent, isStreaming: message.isStreaming,
            previous: nil, highlighting: &highlighting)
    }

    @Test func twoEditorsShareOneDocumentAndEitherCanLeaveFirst() async throws {
        let first = ComposerDocument(content: .init(runs: [.text("hello")]), onChange: {})
        let state = DualComposerState(document: first)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: DualComposerFixture(state: state).environment(AppThemeStore()))
        hosted.show(controller)
        defer { hosted.close() }
        let root: UIView = controller.view

        let pair = try await textViews(in: root, count: 2)
        #expect(pair[0].textStorage === pair[1].textStorage)
        #expect(first.buffer === pair[0].textStorage)
        try await type(" world", into: pair[1], at: 5, root: root)
        #expect(pair[0].text == "hello world")
        first.edit(.insert(.init(runs: [.text("!")])))
        await layout(root)
        #expect(first.content.expandedText == "hello world!")
        #expect(pair[0].text == "hello world!")

        pair[1].resignFirstResponder()
        state.showsViewer = false
        let chat = try #require(try await textViews(in: root, count: 1).first)
        #expect(pair.contains { $0 === chat })
        try await type("?", into: chat, at: chat.textStorage.length, root: root)
        #expect(first.content.expandedText == "hello world!?")

        state.showsViewer = true
        let remounted = try await textViews(in: root, count: 2)
        let reopened = try #require(remounted.first { $0 !== chat })
        #expect(reopened.text == "hello world!?")
        chat.resignFirstResponder()
        state.showsChat = false
        let viewerOnly = try await textViews(in: root, count: 1)
        #expect(viewerOnly.first === reopened)
        try await type(".", into: reopened, at: reopened.textStorage.length, root: root)
        #expect(first.content.expandedText == "hello world!?.")
        #expect(first.buffer === reopened.textStorage)

        state.showsChat = true
        _ = try await textViews(in: root, count: 2)
        let second = ComposerDocument(content: .init(runs: [.text("other")]), onChange: {})
        state.document = second
        let swapped = try await textViews(in: root, count: 2)
        #expect(swapped.allSatisfy { $0.text == "other" })
        #expect(!(first.buffer is NSTextStorage))
        #expect(first.content.expandedText == "hello world!?.")
        try await type(" draft", into: swapped[1], at: 5, root: root)
        #expect(second.content.expandedText == "other draft")
        #expect(swapped[0].text == "other draft")
        swapped[1].resignFirstResponder()
    }

    @Test func aCoveredEditorRemountingLeavesEditsWithTheForegroundEditor() async throws {
        let document = ComposerDocument(content: .init(runs: [.text("hello")]), onChange: {})
        let state = DualComposerState(document: document)
        state.showsViewer = false
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: DualComposerFixture(state: state).environment(AppThemeStore()))
        hosted.show(controller)
        defer { hosted.close() }
        let root: UIView = controller.view

        let chat = try #require(try await textViews(in: root, count: 1).first)
        state.chatVisibility.isVisible = false
        state.showsViewer = true
        let viewer = try #require(try await textViews(in: root, count: 2).first { $0 !== chat })
        try await type(" world", into: viewer, at: 5, root: root)

        state.showsChat = false
        _ = try await textViews(in: root, count: 1)
        state.showsChat = true
        let remounted = try #require(try await textViews(in: root, count: 2).first { $0 !== viewer })
        remounted.selectedRange = NSRange(location: 0, length: 0)
        document.edit(.insert(.init(runs: [.text("!")])))
        await layout(root)

        #expect(document.content.expandedText == "hello world!")
        #expect(viewer.selectedRange == NSRange(location: 12, length: 0))
        #expect(remounted.selectedRange == NSRange(location: 0, length: 0))
        viewer.resignFirstResponder()
    }

    @Test func anEditorTakingOverEditsAdoptsTheDocumentSelection() async throws {
        let document = ComposerDocument(content: .init(runs: [.text("hello")]), onChange: {})
        let state = DualComposerState(document: document)
        state.showsViewer = false
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: DualComposerFixture(state: state).environment(AppThemeStore()))
        hosted.show(controller)
        defer { hosted.close() }
        let root: UIView = controller.view

        let chat = try #require(try await textViews(in: root, count: 1).first)
        #expect(chat.selectedRange == NSRange(location: 0, length: 0))
        state.chatVisibility.isVisible = false
        state.showsViewer = true
        let viewer = try #require(try await textViews(in: root, count: 2).first { $0 !== chat })
        try await type(" world", into: viewer, at: 5, root: root)
        viewer.resignFirstResponder()
        state.chatVisibility.isVisible = true
        state.showsViewer = false
        _ = try await textViews(in: root, count: 1)
        #expect(chat.selectedRange == NSRange(location: 11, length: 0))

        document.edit(.insert(.init(runs: [.text("!")])))
        await layout(root)
        #expect(document.content.expandedText == "hello world!")
        #expect(chat.selectedRange == NSRange(location: 12, length: 0))
        state.chatVisibility.isVisible = false
        state.showsViewer = true
        let reopened = try #require(try await textViews(in: root, count: 2).first { $0 !== chat })
        #expect(reopened.selectedRange == NSRange(location: 12, length: 0))
    }

    @Test func theForegroundEditorResumesAtTheCoverCaret() async throws {
        let document = ComposerDocument(content: .init(runs: [.text("hello")]), onChange: {})
        let state = DualComposerState(document: document)
        state.showsViewer = false
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: DualComposerFixture(state: state).environment(AppThemeStore()))
        hosted.show(controller)
        defer { hosted.close() }
        let root: UIView = controller.view

        let chat = try #require(try await textViews(in: root, count: 1).first)
        state.chatVisibility.isVisible = false
        state.showsViewer = true
        let viewer = try #require(try await textViews(in: root, count: 2).first { $0 !== chat })
        #expect(!chat.becomeFirstResponder())
        try await type(" world", into: viewer, at: 5, root: root)
        viewer.selectedRange = NSRange(location: 3, length: 0)
        await layout(root)
        viewer.resignFirstResponder()
        state.chatVisibility.isVisible = true
        state.showsViewer = false
        _ = try await textViews(in: root, count: 1)

        #expect(chat.becomeFirstResponder())
        await layout(root)
        #expect(chat.selectedRange == NSRange(location: 3, length: 0))
        chat.insertText("X")
        await layout(root)
        #expect(document.content.expandedText == "helXlo world")
        chat.resignFirstResponder()
    }

    private func type(_ text: String, into view: UITextView, at location: Int, root: UIView) async throws {
        #expect(view.becomeFirstResponder())
        view.selectedRange = NSRange(location: location, length: 0)
        view.insertText(text)
        await layout(root)
    }

    private func textViews(in root: UIView, count: Int) async throws -> [UITextView] {
        var found: [UITextView] = []
        for _ in 0..<20 {
            await layout(root)
            found = allTextViews(root)
            if found.count == count { return found }
        }
        Issue.record("Expected \(count) composer text views, found \(found.count)")
        throw CocoaError(.coderInvalidValue)
    }

    private func allTextViews(_ view: UIView) -> [UITextView] {
        if let text = view as? UITextView, text.accessibilityIdentifier == "codex-composer-input" { return [text] }
        return view.subviews.flatMap(allTextViews)
    }

    private func withComposer(_ document: ComposerDocument, attach: @escaping @MainActor (Pasteboard.Content) -> Void = { _ in },
                              check: (UITextView) async throws -> Void) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: ComposerFixture(document: document, attach: attach).environment(AppThemeStore()))
        hosted.show(controller)
        defer { hosted.close() }
        var textView: UITextView?
        for _ in 0..<20 {
            await layout(controller.view)
            textView = findTextView(controller.view)
            if textView != nil { break }
        }
        let view = try #require(textView)
        #expect(view.textLayoutManager != nil)
        #expect(view.becomeFirstResponder())
        await layout(view)
        try await check(view)
        view.resignFirstResponder()
    }

    private func findTextView(_ view: UIView) -> UITextView? {
        if let text = view as? UITextView, text.accessibilityIdentifier == "codex-composer-input" { return text }
        return view.subviews.lazy.compactMap(findTextView).first
    }

    private func layout(_ view: UIView) async {
        view.setNeedsLayout()
        view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(30))
    }
}

private struct MenuTestButtonAction {
    let frame: CGRect
    let trigger: @MainActor () -> Void
}

private struct MenuTestButtonStyle: PrimitiveButtonStyle {
    let record: @MainActor (UUID, MenuTestButtonAction?) -> Void

    func makeBody(configuration: Configuration) -> some View {
        CapturedButton(configuration: configuration, record: record)
    }

    private struct CapturedButton: View {
        let configuration: PrimitiveButtonStyleConfiguration
        let record: @MainActor (UUID, MenuTestButtonAction?) -> Void
        @State private var id = UUID()

        var body: some View {
            configuration.label
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { _, frame in
                    record(id, .init(frame: frame, trigger: { configuration.trigger() }))
                }
                .onDisappear { record(id, nil) }
        }
    }
}

private struct PlainTextControl: UIViewRepresentable {
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: true)
        view.text = "plain text"
        view.accessibilityIdentifier = "codex-composer-input"
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {}
    static func dismantleUIView(_ view: UITextView, coordinator: ()) { view.resignFirstResponder() }
}

private struct ComposerFixture: View {
    let document: ComposerDocument
    var attach: @MainActor (Pasteboard.Content) -> Void = { _ in }
    @State private var focus = false

    var body: some View {
        ComposerTextInput(document: document, prompt: "Message", focus: $focus,
            actions: ComposerInputActions(send: { Issue.record("Editing must not send") }, lastSentPrompt: { nil },
                stop: { false }, attach: attach, openPastedText: { _ in }, dropTargetChanged: { _ in }), maximumLines: 6)
            .frame(width: 320)
            .padding()
    }
}

@Observable
@MainActor
private final class DualComposerState {
    var document: ComposerDocument
    var showsChat = true
    var showsViewer = true
    let chatVisibility = SurfaceVisibilityState(isVisible: true)

    init(document: ComposerDocument) { self.document = document }
}

private struct DualComposerFixture: View {
    let state: DualComposerState

    var body: some View {
        VStack {
            if state.showsChat {
                ComposerFixture(document: state.document).id(ObjectIdentifier(state.document))
                    .environment(\.surfaceVisibility, SurfaceVisibility(state.chatVisibility))
            }
            if state.showsViewer { ComposerFixture(document: state.document).id(ObjectIdentifier(state.document)) }
        }
    }
}
