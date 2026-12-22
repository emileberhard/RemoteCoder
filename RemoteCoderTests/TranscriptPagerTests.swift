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

    @Test func aLeftPageKeepsItsOwnMessages() async throws {
        let pager = try HostedPager()
        defer { pager.close() }
        let first = try await pager.open("first")
        try await pager.open("second")
        try await Task.sleep(for: .milliseconds(100))
        #expect(first.shownThread == "first")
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
    private let crossfade = TranscriptCrossfade()
    private let chat = SharedChat()
    private var store = RenderedMessageStore()
    private(set) var pagesBuilt = 0
    private weak var shown: PageProbe?

    init() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        hosted = HostedWindow(scene: scene)
        let content = TranscriptPageContent { [unowned self] in
            PageProbeView(chat: chat, makeProbe: { self.pagesBuilt += 1; return PageProbe() }, appeared: { self.shown = $0 })
        }
        hosted.show(UIHostingController(rootView: PagerScreen(chat: chat, content: content).environment(\.transcriptCrossfade, crossfade)))
    }

    func replaceStore() {
        store.retire()
        store = RenderedMessageStore()
    }

    @discardableResult
    func open(_ thread: String) async throws -> PageProbe {
        shown = nil
        chat.show(thread, in: store)
        try #require(await waitUntil { self.shown != nil })
        return try #require(shown)
    }

    func close() { hosted.close() }
}

@MainActor
@Observable
private final class SharedChat {
    struct Shown {
        let conversation: ConversationAddress
        let store: RenderedMessageStore
    }

    private let hostID = UUID()
    private(set) var shown: Shown?
    var thread: String { shown?.conversation.threadID ?? "" }

    func show(_ thread: String, in store: RenderedMessageStore) {
        shown = Shown(conversation: ConversationAddress(hostID: hostID, threadID: thread), store: store)
    }
}

private struct PagerScreen: View {
    let chat: SharedChat
    let content: TranscriptPageContent

    var body: some View {
        if let shown = chat.shown {
            TranscriptPager(conversation: shown.conversation, visit: TranscriptReadingPosition(),
                            items: [.message(ChatMessage(role: .user, text: shown.conversation.threadID))],
                            renderedMessages: shown.store, content: content)
        }
    }
}

@MainActor
private final class PageProbe { var shownThread = "" }

private struct PageProbeView: View {
    let chat: SharedChat
    let makeProbe: () -> PageProbe
    let appeared: (PageProbe) -> Void
    @State private var probe: PageProbe?

    var body: some View {
        Text(chat.thread)
            .onAppear {
                let probe = probe ?? makeProbe()
                self.probe = probe
                probe.shownThread = chat.thread
                appeared(probe)
            }
            .onChange(of: chat.thread) { probe?.shownThread = chat.thread }
    }
}
