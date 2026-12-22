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
    private let hostID = UUID()
    private let crossfade = TranscriptCrossfade()
    private let chat = SharedChat()
    private let controller = UIHostingController(rootView: AnyView(EmptyView()))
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
        chat.thread = thread
        controller.rootView = AnyView(
            TranscriptPager(conversation: ConversationAddress(hostID: hostID, threadID: thread), visit: TranscriptReadingPosition(),
                            items: [.message(ChatMessage(role: .user, text: thread))], renderedMessages: store,
                            content: TranscriptPageContent { [unowned self] in
                                PageProbeView(chat: chat, makeProbe: { self.pagesBuilt += 1; return PageProbe() }, appeared: { self.shown = $0 })
                            })
                .environment(\.transcriptCrossfade, crossfade)
        )
        try #require(await waitUntil { self.shown != nil })
        return try #require(shown)
    }

    func close() { hosted.close() }
}

@MainActor
@Observable
private final class SharedChat { var thread = "" }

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
