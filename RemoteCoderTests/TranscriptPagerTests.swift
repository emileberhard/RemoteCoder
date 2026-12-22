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

    @Test func aLeftPageLetsGoOfItsPicturesAndGetsThemBack() async throws {
        let pager = try HostedPager()
        defer { pager.close() }
        let first = try await pager.open("first")
        #expect(first.picture != nil)
        try await pager.open("second")
        #expect(await waitUntil { first.picture == nil })
        try await pager.open("first")
        #expect(first.picture != nil)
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
        controller.rootView = AnyView(
            TranscriptPager(conversation: ConversationAddress(hostID: hostID, threadID: thread), visit: TranscriptReadingPosition(),
                            items: [.message(ChatMessage(role: .user, text: thread))], renderedMessages: store,
                            content: TranscriptPageContent { [unowned self] in
                                PageProbeView(makeProbe: { self.pagesBuilt += 1; return PageProbe() }, appeared: { self.shown = $0 })
                            })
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
    weak var picture: Picture?
}

private struct PageProbeView: View {
    let makeProbe: () -> PageProbe
    let appeared: (PageProbe) -> Void
    @Environment(\.transcriptScroll) private var transcript
    @State private var probe: PageProbe?
    @State private var picture: PageProbe.Picture?

    var body: some View {
        Color.clear
            .onAppear {
                let probe = probe ?? makeProbe()
                self.probe = probe
                loadPicture(for: probe)
                appeared(probe)
            }
            .onChange(of: transcript?.visibility.isAttached) {
                if transcript?.visibility.isAttached == false { picture = nil }
            }
    }

    private func loadPicture(for probe: PageProbe) {
        let loaded = picture ?? PageProbe.Picture()
        picture = loaded
        probe.picture = loaded
    }
}
