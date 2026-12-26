#if DEBUG
import SwiftUI

private enum FootprintFixture {
    static let composer = TurnEdits.File.ID(checkout: PreviewFixtures.workingDirectory,
                                            path: "RemoteCoder/UI/Chat/Composer/ChatComposerView.swift")

    static let large = PreviewFixtures.edits([
        ("Core/Sources/RemoteCoderCore/Drafts/DraftStore.swift", .added, 28, 0),
        ("Core/Sources/RemoteCoderCore/Drafts/DraftSyncQueue.swift", .added, 25, 0),
        ("Core/Sources/RemoteCoderCore/Drafts/DraftConflict.swift", .added, 7, 0),
        ("Core/Sources/RemoteCoderCore/Gateway/GatewayClient.swift", .edited, 9, 0),
        ("Core/Sources/RemoteCoderCore/Gateway/GatewayMethods.swift", .edited, 3, 1),
        ("Core/Tests/RemoteCoderCoreTests/Drafts/DraftStoreTests.swift", .added, 17, 0),
        ("Core/Tests/RemoteCoderCoreTests/Drafts/DraftConflictTests.swift", .added, 8, 0),
        (composer.path, .edited, 4, 2),
        ("RemoteCoder/UI/Chat/Composer/ComposerDocument.swift", .edited, 4, 0),
        ("RemoteCoder/UI/Chat/Composer/DraftSyncBadge.swift", .added, 14, 0),
        ("RemoteCoder/UI/Chat/Composer/LegacyDraftCache.swift", .deleted, 0, 14),
        ("RemoteCoder/Chat/ChatScreenModel.swift", .edited, 4, 1),
        ("host-daemon-rs/src/drafts/mod.rs", .added, 11, 0),
        ("host-daemon-rs/src/drafts/sync.rs", .added, 13, 0),
        ("host-daemon-rs/src/rpc/methods.rs", .edited, 2, 0),
        ("host-daemon-rs/tests/drafts_sync.rs", .added, 8, 0),
        ("web-client/src/drafts/draftStore.ts", .added, 13, 0),
        ("web-client/src/composer/Composer.tsx", .edited, 3, 1),
        ("web-client/src/drafts/draftStore.test.ts", .added, 7, 0),
        ("docs/system-architecture.md", .edited, 4, 1),
    ])

    static let small = PreviewFixtures.edits([
        (composer.path, .edited, 1, 1),
        ("RemoteCoder/UI/Chat/Composer/ComposerMetrics.swift", .edited, 2, 1),
    ])

    static let partial = TurnEdits(turnId: "preview", revision: 1, complete: false, checkouts: large.checkouts, files: large.files)

    static func pills(_ files: Int, _ additions: Int, _ deletions: Int) -> ChatScreenPreviewPills {
        ChatScreenPreviewPills(changes: ChangesPillContent(
            view: .lastTurn, count: .known(PreviewFixtures.totals(files: files, additions: additions, deletions: deletions))))
    }

    static let review = ChangeReviewPreparation.review(of: TurnChanges(
        window: .reply("preview"), files: [TurnChanges.File(root: composer.checkout, change: ChangeSnapshot.File(patch: """
        diff --git a/\(composer.path) b/\(composer.path)
        --- a/\(composer.path)
        +++ b/\(composer.path)
        @@ -318,3 +318,5 @@ struct ChatComposerView: View {
         .onChange(of: screen.input) { _, text in
        -    screen.draftCache.store(text)
        -    screen.draftCache.flushIfIdle()
        +    Task { await screen.drafts.save(text) }
        +}
        +.overlay(alignment: .topTrailing) {
        +    DraftSyncBadge(state: screen.draftSyncState)

        """, additions: 4, deletions: 2, omitted: nil, replacedInvalidUtf8: false))],
        unlistedFiles: 0, commands: 0, omittedAgents: 0, complete: true, capturedAtMs: 1_793_631_600_000), revision: 1)
}

private struct LargeTurn: View {
    let edits: TurnEdits
    var openArea: String?
    @State private var presentation = TranscriptRowPresentation(
        store: TranscriptRowPresentations(), rowID: "footprint-preview")

    var body: some View {
        PreviewMessage(user: "Drafts get lost when the phone goes offline mid-send. Make them survive offline and sync when the connection comes back, on iPhone, Mac and web.")
        PreviewThought(seconds: 192)
        PreviewMessage(reply: """
        Drafts now save locally on every keystroke and sync through the gateway when the connection returns. \
        If two devices edited the same draft, the newer edit wins and the older one stays recoverable.

        - `DraftStore` owns local persistence; `DraftSyncQueue` sends pending drafts on reconnect.
        - The gateway gains `drafts/sync` with revision checks, and the web client uses the same rule.
        - The old defaults-based draft cache is gone. Tests cover relaunch, ordering and conflicts on all three sides.
        """)
        PreviewFootprint(edits)
            .environment(\.transcriptRowPresentation, presentation)
            .onAppear { presentation.openArea = openArea }
    }
}

private struct SmallTurn: View {
    let edits: TurnEdits

    var body: some View {
        PreviewMessage(user: "The composer looks a bit tall when it’s folded. Tighten it.")
        PreviewThought(seconds: 23)
        PreviewMessage(reply: "The folded composer is now 36 points tall, and its corner radius follows.")
        PreviewFootprint(edits)
        PreviewMessage(user: "Nice.")
    }
}

private struct FilePreview: View {
    @State private var model = ChangeReviewFixture.model(.ready(FootprintFixture.review))
    @State private var theme = AppThemeStore(previewing: .caribbeanSunset)

    var body: some View {
        if let model, let footprint = ChangeFootprint(FootprintFixture.large) {
            ChangedFileView(model: model, footprint: footprint, fileID: FootprintFixture.composer, show: { _ in },
                            canAddComments: true, onAddComments: { _ in true }, close: {})
                .tint(theme.theme.colors.accentTint)
                .environment(theme)
        }
    }
}

#Preview("Large turn") {
    ChatScreenPreview(pills: FootprintFixture.pills(20, 184, 20)) { LargeTurn(edits: FootprintFixture.large) }
}

#Preview("Opened area") {
    ChatScreenPreview(pills: FootprintFixture.pills(20, 184, 20)) { LargeTurn(edits: FootprintFixture.large, openArea: "RemoteCoder") }
}

#Preview("Opened area · dark") {
    ChatScreenPreview(pills: FootprintFixture.pills(20, 184, 20)) { LargeTurn(edits: FootprintFixture.large, openArea: "RemoteCoder") }.preferredColorScheme(.dark)
}

#Preview("Small turn") {
    ChatScreenPreview(pills: FootprintFixture.pills(2, 3, 2)) { SmallTurn(edits: FootprintFixture.small) }
}

#Preview("Small turn · dark") {
    ChatScreenPreview(pills: FootprintFixture.pills(2, 3, 2)) { SmallTurn(edits: FootprintFixture.small) }.preferredColorScheme(.dark)
}

#Preview("One file") {
    ChatScreenPreview(pills: FootprintFixture.pills(1, 1, 1)) { SmallTurn(edits: PreviewFixtures.edits([(FootprintFixture.composer.path, .edited, 1, 1)])) }
}

#Preview("Incomplete turn") {
    ChatScreenPreview(pills: ChatScreenPreviewPills(changes: ChangesPillContent(view: .lastTurn, count: .unknown))) {
        LargeTurn(edits: FootprintFixture.partial)
    }
}

#Preview("Larger text") {
    ChatScreenPreview(pills: FootprintFixture.pills(20, 184, 20)) { LargeTurn(edits: FootprintFixture.large, openArea: "RemoteCoder") }.dynamicTypeSize(.accessibility5)
}

#Preview("File") {
    FilePreview()
}

#Preview("File · dark") {
    FilePreview().preferredColorScheme(.dark)
}
#endif
