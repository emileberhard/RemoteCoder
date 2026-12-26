#if DEBUG
import SwiftUI

enum ChangeReviewFixture {
    static let checkout = "/Users/agent/RemoteCoder"
    static let notesCheckout = "/Users/agent/notes"

    private static func file(_ path: String, checkout: Int = 0, _ kind: TurnEdits.File.Kind, _ additions: Int? = nil, _ deletions: Int = 0,
                             omitted: EditsReview.File.Omission? = nil, patch: String = "") -> EditsReview.File {
        EditsReview.File(edit: TurnEdits.File(path: path, checkout: checkout, kind: kind,
                                              lines: additions.map { .init(additions: $0, deletions: deletions) }, hasPatch: !patch.isEmpty),
                         patch: patch, omitted: omitted)
    }

    static let files = [
        file("RemoteCoder/Chat/ChatScreenModel.swift", .edited, 13, 6, patch: """
        @@ -1366,11 +1366,18 @@
             private func attach(_ claim: SharedItemsInbox.Claim, to draft: ComposerDraft) {
                 guard target.acceptsWork else { return }
                 importFiles(claim.files.map { file in .inOwnDirectory { file } }, for: draft)
        -        switch ComposerPastedText(claim.text.joined(separator: "\\n")) {
        -        case .attachment(let text): drafts.setAttachments(draft.attachments + [.text(text)], in: draft)
        -        case .inline(let text): drafts.document(for: draft).edit(.insert(.init(runs: [.text(text)])))
        -        case nil: break
        -        }
        +        insertPastedText(claim.text.joined(separator: "\\n"), into: draft)
        +    }
        +
        +    func insertReviewComments(_ text: String) -> Bool {
        +        guard target.acceptsWork, acceptsConversationInput, let draft = currentDraft else { return false }
        +        insertPastedText(text, into: draft)
        +        return true
             }
        \u{20}
        @@ -1402,7 +1413,7 @@
             func resumeStagedUploads() {
                 guard target.acceptsWork, let draft = currentDraft else { return }
        -        target.fileImports.resume(in: draft)
        +        target.fileImports.resume(in: draft, priority: .userInitiated)
             }

        """),
        file("docs/change-review.md", .added, 4, patch: """
        @@ -0,0 +1,4 @@
        +# Change review
        +
        +The gateway records what each turn changed and the app
        +renders it per file, with comments that go back to the agent.

        """),
        file("Sources/Legacy.swift", .deleted, 0, 3, patch: """
        @@ -1,3 +0,0 @@
        -struct Legacy {
        -    let value = 42
        -}

        """),
        file("Assets/icon.png", .edited),
        file("web-client/package-lock.json", .edited, 4120, 3870, omitted: .tooLarge),
        file("todo.md", checkout: 1, .edited, 1, 1, patch: """
        @@ -1,3 +1,3 @@
         # Today
        -- Review the drafts branch
        +- [x] Review the drafts branch
         - Ship 3.91

        """),
    ]

    static func review(_ files: [EditsReview.File] = files, complete: Bool = true, unlistedFiles: Int = 0) -> ChangeReview {
        ChangeReviewPreparation.review(of: EditsReview(complete: complete, checkouts: [checkout, notesCheckout], files: files,
                                                       unlistedFiles: unlistedFiles, capturedAtMs: 1_793_631_600_000), turnID: nil, revision: 1)
    }

    @MainActor
    static func model(_ state: ChangeReviewModel.State, turnID: String? = "preview", notes: [ReviewNote] = []) -> ChangeReviewModel? {
        let host = GatewayHostConfiguration(id: UUID(), name: "Preview", hostname: "127.0.0.1", port: 1,
                                            authToken: "preview", transport: .trustedNetwork)
        guard let client = try? GatewayClient(host: host, routes: nil) else { return nil }
        let model = ChangeReviewModel(conversation: "preview", client: client)
        model.showPreview(state, turnID: turnID, notes: notes)
        return model
    }

    static let comment = ReviewNote(
        anchor: ReviewNote.Anchor(file: .init(checkout: checkout, path: "RemoteCoder/Chat/ChatScreenModel.swift"), line: 1372, side: .addition,
                                  excerpt: "    func insertReviewComments(_ text: String) -> Bool {"),
        text: "Return the outcome so the sheet only closes when the comments landed.")

    static let hiddenComment = ReviewNote(
        anchor: ReviewNote.Anchor(file: .init(checkout: checkout, path: "docs/architecture.md"), line: 3, side: .addition,
                                  excerpt: "The gateway owns the record."),
        text: "Say what happens to untracked files.")
}

private struct ChangeReviewPreview: View {
    @State private var model: ChangeReviewModel?
    @State private var theme = AppThemeStore()

    init(_ state: ChangeReviewModel.State, turnID: String? = "preview", notes: [ReviewNote] = [], collapsing paths: Set<String> = []) {
        let model = ChangeReviewFixture.model(state, turnID: turnID, notes: notes)
        if let model, case .ready(let review) = state {
            for file in review.files where paths.contains(file.path) { model.toggleCollapsed(file) }
        }
        _model = State(initialValue: model)
    }

    var body: some View {
        if let model {
            NavigationStack {
                ChangeReviewView(model: model, remoteHomePath: "/Users/agent", canAddComments: true, onAddComments: { _ in true })
                    .navigationTitle("Changes")
                    .inlineNavigationTitle()
            }
            .environment(theme)
        } else {
            Text("Could not create the preview gateway client.")
        }
    }
}

#Preview("A · This turn") {
    ChangeReviewPreview(.ready(ChangeReviewFixture.review()))
}

#Preview("B · Comments") {
    ChangeReviewPreview(.ready(ChangeReviewFixture.review()), notes: [ChangeReviewFixture.comment, ChangeReviewFixture.hiddenComment])
}

#Preview("C · Dark") {
    ChangeReviewPreview(.ready(ChangeReviewFixture.review()), notes: [ChangeReviewFixture.comment])
        .preferredColorScheme(.dark)
}

#Preview("D · Loading") {
    ChangeReviewPreview(.loading)
}

#Preview("E · No net changes") {
    ChangeReviewPreview(.ready(ChangeReviewFixture.review([])), notes: [ChangeReviewFixture.hiddenComment])
}

#Preview("F · Not counted") {
    ChangeReviewPreview(.ready(ChangeReviewFixture.review([], complete: false)))
}

#Preview("G · File states") {
    ChangeReviewPreview(.ready(ChangeReviewFixture.review(unlistedFiles: 41)), collapsing: ["RemoteCoder/Chat/ChatScreenModel.swift"])
}

#Preview("H · Whole chat only") {
    ChangeReviewPreview(.ready(ChangeReviewFixture.review(complete: false)), turnID: nil)
}

#Preview("I · Older host") {
    ChangeReviewPreview(.failed("Update RemoteCoder on this host to review changes."))
}
#endif
