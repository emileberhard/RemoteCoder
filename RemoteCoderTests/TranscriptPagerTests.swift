import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

@Suite(.serialized)
@MainActor
struct TranscriptPagerTests {
    @Test func returningToARecentChatShowsTheSamePage() async throws {
        let pager = try await HostedPager()
        defer { await pager.close() }
        let first = try await pager.open("first")
        try await pager.open("second")
        #expect(try await pager.open("first") === first)
        #expect(pager.pagesBuilt == 2)
    }

    @Test func aLeftPageKeepsItsOwnMessages() async throws {
        let pager = try await HostedPager()
        defer { await pager.close() }
        let first = try await pager.open("first")
        try await pager.open("second")
        try await Task.sleep(for: .milliseconds(100))
        #expect(first.shownMessages == ["first"])
    }

    @Test func aPageOfARemovedHostIsNotKept() async throws {
        let pager = try await HostedPager()
        defer { await pager.close() }
        weak let removed = try await pager.open("first")
        pager.replaceStore()
        try await pager.open("second")
        #expect(await waitUntil { removed == nil })
    }
}

@MainActor
private final class HostedPager {
    private let fixture: WorkspaceFixture
    private let screen: ChatScreenModel
    private let hosted: HostedWindow
    private let crossfade = TranscriptCrossfade()
    private var store = RenderedMessageStore()
    private(set) var pagesBuilt = 0
    private weak var shown: PageProbe?

    init() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        fixture = await WorkspaceFixture()
        screen = try #require(fixture.workspace.selectedScreen)
        hosted = HostedWindow(scene: scene)
        for thread in ["first", "second"] {
            let message = ChatMessage(role: .user, text: thread)
            screen.target.renderedMessages.renderNow([message])
            screen.target.recentConversations.recordWarmed(
                ConversationSnapshot(conversationID: UUID(), ownerID: UUID(), threadID: thread, revision: 1, messages: [message],
                                     timelines: [], items: [.message(message)], lastTurnCompletedAt: nil), session: nil)
        }
        hosted.show(UIHostingController(rootView: PagerScreen(
            screen: screen, store: { [unowned self] in store },
            makeProbe: { [unowned self] in pagesBuilt += 1; return PageProbe() }, appeared: { [unowned self] in shown = $0 }
        ).environment(\.transcriptCrossfade, crossfade)))
    }

    func replaceStore() {
        store.retire()
        store = RenderedMessageStore()
    }

    @discardableResult
    func open(_ thread: String) async throws -> PageProbe {
        shown = nil
        screen.showTranscript(identity: thread, threadID: thread)
        try #require(await waitUntil { self.shown?.shownMessages == [thread] })
        return try #require(shown)
    }

    func close() async {
        hosted.close()
        await fixture.cleanUp()
    }
}

@MainActor
private final class PageProbe { var shownMessages: [String] = [] }

private struct PagerScreen: View {
    let screen: ChatScreenModel
    let store: () -> RenderedMessageStore
    let makeProbe: () -> PageProbe
    let appeared: (PageProbe) -> Void

    var body: some View {
        let items = screen.presentedTranscriptItems
        TranscriptPager(conversation: ConversationAddress(hostID: screen.hostID, threadID: screen.transcriptIdentity),
                        visit: screen.transcriptReadingPosition, items: items, renderedMessages: store(),
                        content: TranscriptPageContent { [makeProbe, appeared] in
                            PageProbeView(messages: items.compactMap { if case .message(let message) = $0 { message.text } else { nil } },
                                          makeProbe: makeProbe, appeared: appeared)
                        })
    }
}

private struct PageProbeView: View {
    let messages: [String]
    let makeProbe: () -> PageProbe
    let appeared: (PageProbe) -> Void
    @State private var probe: PageProbe?

    var body: some View {
        Text(messages.joined())
            .onAppear {
                let probe = probe ?? makeProbe()
                self.probe = probe
                probe.shownMessages = messages
                appeared(probe)
            }
            .onChange(of: messages) { probe?.shownMessages = messages }
    }
}
