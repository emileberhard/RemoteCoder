import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

@Suite(.serialized)
@MainActor
struct TranscriptScrollRenderingTests {
    @Test func hiddenRevealsDropMarksFromEveryPublication() async throws {
        let store = RenderedMessageStore()
        var message = ChatMessage(role: .codex, text: "One", isStreaming: true)
        await store.prepare([message])
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: ChatBubble(message: message, renderedMessages: store,
            onFork: nil, onEditAsFork: nil, onCountChanges: nil, deliveryActions: nil).environment(AppThemeStore())
            .environment(\.scenePhase, .active).environment(\.surfaceVisibility, SurfaceVisibility(SurfaceVisibilityState(isVisible: false))))
        hosted.show(controller)
        defer { hosted.close(); store.retire() }
        controller.view.layoutIfNeeded()
        for text in ["One two", "One two three"] {
            message.text = text
            await store.prepare([message])
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            #expect(!store.hasPendingWordHaptics(for: message.id))
            let begin = try #require(store[message.id]?.reveal.hapticBegins.last)
            #expect(store.nextStreamingHaptic(for: message.id, at: begin + 0.01) == nil)
        }
    }

    @Test func aChatLeftWhileReadingEarlierMessagesReturnsAtTheLatestAndStillLoadsEarlierOnes() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        let (chat, other) = (address("chat"), address("other"))
        let messages = conversation("Chat", turns: 30)
        await fixture.visit(chat, showing: messages)
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture)
            .environment(AppThemeStore()).environment(\.scenePhase, .active))
        hosted.show(controller)
        defer { hosted.close(); fixture.store.retire() }
        let transcript = try await waitForTranscript(in: controller.view)
        let read = ChatStreamItem.message(messages[10]).id
        fixture.request = TranscriptRowRequest(rowID: read, anchor: .top, motion: .instant)
        try #require(await waitUntil { transcript.visibility.visibleRowIDs.contains(read) })
        #expect(!transcript.restsAtLatest)

        await fixture.visit(other, showing: conversation("Other", turns: 2))
        let between = try await waitForTranscript(in: controller.view, replacing: transcript)
        fixture.request = nil
        let contentCount = fixture.firstContentCount
        let written = ChatMessage(role: .codex, text: "Written while away")
        await fixture.visit(chat, showing: messages + [written])
        let returned = try await waitForTranscript(in: controller.view, replacing: between)
        #expect(returned === transcript)
        #expect(await waitUntil { returned.visibility.visibleRowIDs.contains(ChatStreamItem.message(written).id) && returned.restsAtLatest })
        #expect(fixture.firstContentCount > contentCount)

        let first = ChatStreamItem.message(messages[0]).id
        fixture.request = TranscriptRowRequest(rowID: first, anchor: .top, motion: .instant)
        #expect(await waitUntil { returned.visibility.visibleRowIDs.contains(first) })
    }

    @Test func theLatestMessageStaysAboveAMessageFieldThatGrows() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        await fixture.visit(address("chat"), showing: conversation("Chat", turns: 8))
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture)
            .environment(AppThemeStore()).environment(\.scenePhase, .active))
        hosted.show(controller)
        defer { hosted.close(); fixture.store.retire() }
        let transcript = try await waitForTranscript(in: controller.view)
        for height in [100.0, 260, 90] as [CGFloat] {
            fixture.composerHeight = height
            #expect(await waitUntil {
                controller.view.layoutIfNeeded()
                return abs(transcript.adjustedContentInset.bottom - height - controller.view.safeAreaInsets.bottom) < 0.5
                    && transcript.restsAtLatest
            })
        }
    }

    private func address(_ thread: String) -> ConversationAddress { ConversationAddress(hostID: UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID(), threadID: thread) }

    func conversation(_ name: String, turns: Int) -> [ChatMessage] {
        (0..<turns).flatMap { index in [
            ChatMessage(role: .user, text: "\(name) question \(index)"),
            ChatMessage(role: .codex, text: String(repeating: "\(name) answer \(index).\n\n", count: 12))
        ] }
    }

    private func waitForTranscript(in view: UIView, replacing previous: TranscriptScrollContainer? = nil) async throws -> TranscriptScrollContainer {
        var found: TranscriptScrollContainer?
        _ = await waitUntil {
            view.layoutIfNeeded()
            found = transcripts(in: view).first { $0 !== previous && $0.restsAtLatest && !$0.mountedRowIDs.isEmpty }
            return found != nil
        }
        return try #require(found)
    }

    private func transcripts(in view: UIView) -> [TranscriptScrollContainer] {
        (view as? TranscriptScrollContainer).map { [$0] } ?? view.subviews.flatMap { transcripts(in: $0) }
    }

    @Test func sendingFromHistoryFollowsTheEndOfALongMessageAndItsReply() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        let earlier = ChatMessage(role: .user, text: "Earlier question")
        let answer = ChatMessage(role: .codex, text: String(repeating: "Earlier answer.\n\n", count: 50))
        await fixture.show([earlier, answer])
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(controller)
        defer { hosted.close(); fixture.store.retire() }
        let transcript = try await waitForTranscript(in: controller.view)
        let read = ChatStreamItem.message(earlier).id
        fixture.request = TranscriptRowRequest(rowID: read, anchor: .top, motion: .instant)
        try #require(await waitUntil { transcript.visibility.visibleRowIDs.contains(read) && !transcript.restsAtLatest })

        let sent = ChatMessage(role: .user, text: String(repeating: "A long outgoing message.\n", count: 80))
        await fixture.show([earlier, answer, sent])
        fixture.request = TranscriptRowRequest(rowID: TranscriptAnchor.bottom, anchor: .bottom, motion: .animated)
        #expect(await waitUntil { transcript.index?.last?.id == ChatStreamItem.message(sent).id && transcript.restsAtLatest })
        let reply = ChatMessage(role: .codex, text: String(repeating: "New response.\n\n", count: 30))
        await fixture.show([earlier, answer, sent, reply])
        #expect(await waitUntil { transcript.index?.last?.id == ChatStreamItem.message(reply).id && transcript.restsAtLatest })
    }

    @Test func aClosingDrawerDefersOnlyTheEarlierRowsUntilItRests() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        await fixture.show((0..<30).flatMap { index in [
            ChatMessage(role: .user, text: "Question \(index)"),
            ChatMessage(role: .codex, text: "Answer \(index)"),
        ] })
        let drawer = DrawerPresentation(isOpen: true)
        drawer.isOpen = false
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture)
            .environment(AppThemeStore()).environment(drawer))
        hosted.show(controller)
        defer { hosted.close(); fixture.store.retire() }
        let transcript = try await waitForTranscript(in: controller.view)
        let visible = transcript.mountedRowIDs
        let index = try #require(transcript.index)
        #expect(visible.allSatisfy { index.row(for: $0).map { $0.maxY > transcript.bounds.minY && $0.minY < transcript.bounds.maxY } == true })

        drawer.rest(open: false)
        #expect(await waitUntil { transcript.mountedRowIDs.count > visible.count })
    }

    @Test func aVisualInATallMessageCountsAsVisibleOnlyWhileItIsOnScreen() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let container = TranscriptScrollContainer()
        let store = RenderedMessageStore()
        let presentations = TranscriptRowPresentations()
        let probe = OccurrenceProbe()
        var environment = EnvironmentValues()
        environment.transcriptScroll = container
        let rows = TranscriptRow.make(.message(ChatMessage(role: .codex, text: "Report")))
        await store.prepare(rows.compactMap(\.message))
        let controller = UIViewController()
        controller.view.addSubview(container)
        hosted.show(controller)
        defer { hosted.close(); store.retire() }
        container.frame = controller.view.bounds
        container.setRows(rows.map { TranscriptRowInputs(row: $0, isForkable: false, isEditable: false, countsChanges: false, edgeStatus: nil,
                                                         canSendQueuedMessage: false) },
                          presentations: presentations, renderedMessages: store, reservedBottom: 0, animatesChanges: false,
                          environment: environment, environmentInputs: TranscriptHostEnvironment(environment, themeStore: AppThemeStore(), codeExportPresenter: nil)) { _ in AnyView(OccurrenceProbeRow(probe: probe)) }
        try #require(await waitUntil { container.restsAtLatest && container.contentSize.height > 6_000 })
        #expect(!probe.isVisible)
        let first = try #require(container.index?.first)
        for (offset, shown) in [(2_900.0, true), (3_400.0, false), (2_400.0, true), (0.0, false)] {
            container.contentOffset.y = first.minY + offset
            #expect(await waitUntil { probe.isVisible == shown })
        }
        #expect(container.visibility.visibleRowIDs == [first.id])
    }
}

@MainActor
@Observable
private final class OccurrenceProbe {
    var isVisible = false
}

private struct OccurrenceProbeRow: View {
    @Bindable var probe: OccurrenceProbe

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 3_000)
            Color.blue.frame(height: 300).modifier(HTMLVisualOccurrenceVisibility(isVisible: $probe.isVisible))
            Color.clear.frame(height: 3_000)
        }
    }
}

@MainActor
@Observable
private final class TranscriptScrollFixture {
    var readingPosition = TranscriptReadingPosition()
    let rowPresentations = TranscriptRowPresentations()
    let readingScope = UUID()
    let store = RenderedMessageStore()
    private(set) var stream = TranscriptStream.empty
    var items: [ChatStreamItem] {
        get { stream.items }
        set { stream = TranscriptStream(newValue, following: stream) }
    }
    var request: TranscriptRowRequest?
    var conversation: ConversationAddress?
    var composerHeight: CGFloat = 100
    @ObservationIgnored var firstContentCount = 0

    func visit(_ address: ConversationAddress, showing messages: [ChatMessage]) async {
        await store.prepare(messages)
        conversation = address
        readingPosition = TranscriptReadingPosition()
        items = messages.map(ChatStreamItem.message)
    }

    func show(_ messages: [ChatMessage]) async {
        await store.prepare(messages)
        items = messages.map(ChatStreamItem.message)
    }
}

private struct TranscriptScrollFixtureView: View {
    let fixture: TranscriptScrollFixture

    var body: some View {
        ChatTranscriptView(conversation: fixture.conversation, stream: fixture.stream, readingPosition: fixture.readingPosition, rowPresentations: fixture.rowPresentations, readingScope: fixture.readingScope, retainedSurfaces: nil, renderedMessages: fixture.store, forkBoundaries: [:], editBases: [:],
            scrollToRow: fixture.request,
            onFork: { _ in }, onEditAsFork: { _ in }, countChanges: nil, deliveryActions: MessageDeliveryActions(sendNow: nil, edit: { _ in }, remove: { _ in }),
            onToggleTimeline: { _ in }, questionCard: { _ in EmptyView() },
            onRefreshCompaction: {},
            onBackgroundTap: {}, historyEdgeStatus: [:], canPrefetchOlderHistory: true, canLoadHistory: true, onLoadHistory: { _ in nil }, onShowLatest: {},
            onFirstContent: { fixture.firstContentCount += 1 },
            bottomBar: EmptyView?.none)
            .safeAreaInset(edge: .top) { Text("Transcript rendering test").padding() }
            .safeAreaInset(edge: .bottom, spacing: 0) { Text("Composer").frame(height: fixture.composerHeight) }
    }
}

extension TranscriptScrollRenderingTests {
    @Test func aHistoryReadTheModelCannotStartWaitsForReadinessInsteadOfRetrying() async throws {
        let fixture = UnreadyHistoryRenderFixture()
        await fixture.publish(newerCursor: "after-5")
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let host = UIHostingController(rootView: UnreadyHistoryRenderView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(host)
        defer { hosted.close(); fixture.store.retire() }
        _ = try await waitForTranscript(in: host.view)
        #expect(fixture.attempts == 0)
        fixture.canLoadHistory = true
        #expect(await waitUntil { fixture.started == 1 })
    }
}

@MainActor @Observable
private final class UnreadyHistoryRenderFixture {
    let readingPosition = TranscriptReadingPosition()
    let rowPresentations = TranscriptRowPresentations()
    let readingScope = UUID()
    let store = RenderedMessageStore()
    private(set) var stream = TranscriptStream.empty
    var items: [ChatStreamItem] {
        get { stream.items }
        set { stream = TranscriptStream(newValue, following: stream) }
    }
    var canLoadHistory = false
    var attempts = 0
    var started = 0

    func load(_ kind: HistoryEdge.Kind) -> Task<Void, Never>? {
        attempts += 1
        guard canLoadHistory else { return nil }
        started += 1
        return Task { await publish(newerCursor: nil) }
    }

    func publish(newerCursor: String?) async {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        let entries = (0..<6).reversed().map { index in
            CodexAppServerV2.ThreadItemsListResponse.Entry(turnId: "turn-\(index)",
                item: .agentMessage(id: "reply-\(index)", text: "Loaded reply \(index)"), isComplete: true)
        }
        state.merge(.fixture(wire: entries, newer: newerCursor))
        let projected = ConversationProjection.project(state)
        await store.prepare(projected.messages)
        items = projected.items
    }
}

private struct UnreadyHistoryRenderView: View {
    let fixture: UnreadyHistoryRenderFixture
    var body: some View {
        ChatTranscriptView(conversation: nil, stream: fixture.stream, readingPosition: fixture.readingPosition, rowPresentations: fixture.rowPresentations, readingScope: fixture.readingScope, retainedSurfaces: nil, renderedMessages: fixture.store, forkBoundaries: [:], editBases: [:],
            scrollToRow: nil, onFork: { _ in }, onEditAsFork: { _ in }, countChanges: nil, deliveryActions: MessageDeliveryActions(sendNow: nil, edit: { _ in }, remove: { _ in }),
            onToggleTimeline: { _ in }, questionCard: { _ in EmptyView() },
            onBackgroundTap: {}, historyEdgeStatus: [:], canPrefetchOlderHistory: true, canLoadHistory: fixture.canLoadHistory,
            onLoadHistory: fixture.load, onShowLatest: {},
            onFirstContent: {}, bottomBar: EmptyView?.none)
            .safeAreaInset(edge: .bottom) { Text("Fixture composer").frame(height: 100) }
    }
}
