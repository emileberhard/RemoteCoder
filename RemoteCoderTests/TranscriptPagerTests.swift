import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

@Suite(.serialized)
@MainActor
struct TranscriptPagerTests {
    @Test func returningToARecentChatShowsTheSamePage() async throws {
        let pager = try HostedPager()
        defer { pager.close() }
        let first = try await pager.open("first")
        try await pager.open("second")
        #expect(try await pager.open("first") === first)
        #expect(pager.pagesBuilt == 2)
    }

    @Test func aLeftPageKeepsOnlyItsVisibleRowsAndLetsGoOfTheirPictures() async throws {
        let pager = try HostedPager()
        defer { pager.close() }
        let first = try await pager.open("first")
        let transcript = try #require(first.transcript)
        try #require(await waitUntil { first.pictureCount > 0 && transcript.mountedRowIDs.count > transcript.visibility.visibleRowIDs.count })
        let visible = transcript.visibility.visibleRowIDs
        try await pager.open("second")
        #expect(transcript.mountedRowIDs == visible)
        #expect(await waitUntil { first.pictureCount == 0 })
        try await pager.open("first")
        #expect(await waitUntil { first.pictureCount >= visible.count })
    }

    @Test func aPageOfARemovedHostIsNotKept() async throws {
        let pager = try HostedPager()
        defer { pager.close() }
        weak let removed = try await pager.open("first")
        pager.replaceStore()
        try await pager.open("second")
        #expect(await waitUntil { removed == nil })
    }
}

@MainActor
private final class HostedPager {
    private let hosted: HostedWindow
    private let hostID = UUID()
    private let crossfade = TranscriptCrossfade()
    private let controller = UIHostingController(rootView: AnyView(EmptyView()))
    private var chats: [String: [ChatStreamItem]] = [:]
    private let themeStore = AppThemeStore()
    private var store = RenderedMessageStore()
    private(set) var pagesBuilt = 0
    private weak var shown: PageProbe?

    init() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        hosted = HostedWindow(scene: scene)
        hosted.show(controller)
    }

    func replaceStore() {
        store.retire()
        store = RenderedMessageStore()
    }

    @discardableResult
    func open(_ thread: String) async throws -> PageProbe {
        shown = nil
        let items = chats[thread] ?? (0..<40).map { .message(ChatMessage(role: .user, text: "\(thread) \($0)")) }
        chats[thread] = items
        let rows = TranscriptRow.make(items)
        await store.prepare(rows.compactMap(\.message))
        controller.rootView = AnyView(
            TranscriptPager(conversation: ConversationAddress(hostID: hostID, threadID: thread), visit: TranscriptReadingPosition(),
                            items: items, renderedMessages: store,
                            content: TranscriptPageContent { [unowned self] in
                                PageProbeView(rows: rows, renderedMessages: store, makeProbe: { self.pagesBuilt += 1; return PageProbe() }, appeared: { self.shown = $0 })
                            })
                .environment(themeStore)
                .environment(\.transcriptCrossfade, crossfade)
        )
        try #require(await waitUntil { self.shown != nil })
        return try #require(shown)
    }

    func close() { hosted.close() }
}

@MainActor
private final class PageProbe {
    final class Picture {}
    private let pictures = NSHashTable<Picture>.weakObjects()
    weak var transcript: TranscriptScrollContainer?

    var pictureCount: Int { pictures.allObjects.count }

    func load() -> Picture {
        let picture = Picture()
        pictures.add(picture)
        return picture
    }
}

private struct PageProbeView: View {
    let rows: [TranscriptRow]
    let renderedMessages: RenderedMessageStore
    let makeProbe: () -> PageProbe
    let appeared: (PageProbe) -> Void
    @Environment(\.transcriptScroll) private var transcript
    @State private var presentations = TranscriptRowPresentations()
    @State private var probe: PageProbe?

    var body: some View {
        ZStack {
            if let transcript, let probe {
                TranscriptScrollSurface(container: transcript, rows: rows.map(inputs), items: [], presentations: presentations,
                                        renderedMessages: renderedMessages, reservedBottom: 0, hasHistoryRoom: false, events: TranscriptScrollEvents()) { _ in
                    AnyView(PictureRow(probe: probe))
                }
            }
        }
        .onAppear {
            let probe = probe ?? makeProbe()
            probe.transcript = transcript
            self.probe = probe
            appeared(probe)
        }
    }

    private func inputs(_ row: TranscriptRow) -> TranscriptRowInputs {
        TranscriptRowInputs(row: row, isForkable: false, isEditable: false, countsChanges: false, edgeStatus: nil, canSendQueuedMessage: false)
    }
}

private struct PictureRow: View {
    let probe: PageProbe
    @Environment(\.transcriptRowVisibility) private var visibility
    @State private var picture: PageProbe.Picture?

    var body: some View {
        let isAttached = visibility?.isAttached ?? true
        Color.blue
            .frame(height: 200)
            .onChange(of: isAttached, initial: true) { picture = isAttached ? probe.load() : nil }
    }
}
