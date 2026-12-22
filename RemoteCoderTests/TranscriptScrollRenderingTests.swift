import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

@Suite(.serialized)
@MainActor
struct TranscriptScrollRenderingTests {
    @Test func transcriptSpacingChangesOnlyInsideExpandedThoughts() {
        let photo = ViewedMedia(itemID: "shot", index: 0, path: "/shot.png", caption: "Shot")
        let events = (0..<2).map {
            JobTimelineEvent(id: "event-\($0)", sequence: $0, kind: .toolCall, title: "Read", subtitle: nil, timestamp: nil, details: [])
        }
        func thought(_ id: String, expanded: Bool) -> ChatStreamItem {
            .timeline(JobTimeline(id: id, startedAt: nil, anchorDate: .distantPast, completedAt: nil,
                                  isLive: false, isExpanded: expanded, events: events))
        }
        let rows = [
            .message(ChatMessage(role: .user, text: "Look")),
            thought("collapsed", expanded: false),
            .viewedImages(id: "photos", images: [photo]),
            thought("expanded", expanded: true),
            .message(ChatMessage(role: .codex, text: "Done"))
        ].flatMap(TranscriptRow.make)
        let gaps = zip(rows, rows.dropFirst()).map { previous, next in
            previous.contentInsets.bottom + TranscriptLayout.spacing + next.contentInsets.top
        }
        #expect(gaps == [28, 28, 28, 12, 12, 28])
    }

    @Test func foldingVisualAboveReaderPreservesItsPosition() async throws {
        let fixture = TranscriptScrollFixture()
        let messages = (0..<25).map { index in
            let text = index <= 9 ? "Reading row \(index)." : "Reading row \(index).\n\nOne more detail.\n\nA final detail."
            return ChatMessage(role: .user, text: text)
        }
        await fixture.show(messages)
        let url = try #require(URL(string: "rc-visual:" + String(repeating: "a", count: 64)))
        let reference = try #require(HTMLVisualReference(url: url))
        let version = VisualVersion(reference: reference, itemID: "original")
        var publication = VisualRow(title: "Trip plan", turnID: "first-turn", version: version, placement: .latest)
        fixture.items.insert(.visual(publication), at: 3)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture)
            .environment(AppThemeStore()).environment(\.scenePhase, .active))
        hosted.show(controller)
        defer { hosted.close(); fixture.store.retire() }
        let scroll = try await waitForScroll(in: controller.view)
        let reader = ChatStreamItem.message(messages[9]).id
        fixture.request = TranscriptRowRequest(rowID: reader, anchor: .top, motion: .instant)
        try await settle(scroll)
        let before = try top(of: reader, in: scroll)
        let height = loadedHeight(in: scroll)
        try #require(distanceToLatest(scroll) > 50)
        publication.placement = .earlier
        fixture.items[3] = .visual(publication)
        try #require(await waitUntil { loadedHeight(in: scroll) < height - 50 })
        try await settle(scroll)
        #expect(abs(try top(of: reader, in: scroll) - before) < 1)
    }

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

    @Test func openingFollowsTheLatestThroughHistoryAndBarChanges() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture)
            .environment(AppThemeStore()).environment(\.scenePhase, .active))
        hosted.show(controller)
        defer { hosted.close() }
        try await Task.sleep(for: .milliseconds(100))
        let messages = (0..<30).flatMap { index in [
            ChatMessage(role: .user, text: "Question \(index)"),
            ChatMessage(role: .codex, text: String(repeating: "Reading answer \(index).\n\n", count: 12))
        ] }
        await fixture.show(Array(messages.suffix(4)))
        let scroll = try await waitForScroll(in: controller.view)
        let initialHeight = loadedHeight(in: scroll)
        var largestGap: CGFloat = 0
        for frame in 0..<90 {
            if frame == 4 { await fixture.show(messages) }
            if frame == 10 { fixture.showsBottomBar = true }
            if frame == 55 {
                await fixture.show(messages + [ChatMessage(role: .codex,
                    text: String(repeating: "New content below the retained reader.\n\n", count: 30))])
            }
            try await Task.sleep(for: .milliseconds(16))
            let bottom = scroll.contentOffset.y + scroll.bounds.height - scroll.adjustedContentInset.bottom
            largestGap = max(largestGap, scroll.contentSize.height - bottom)
        }
        #expect(loadedHeight(in: scroll) > initialHeight + scroll.bounds.height)
        #expect(largestGap < 2)
    }

    @Test func aReturnReusesTheChatsPageAtTheLatestMessage() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        let (chat, other) = (address("chat"), address("other"))
        let messages = conversation("Chat", turns: 6)
        await fixture.visit(chat, showing: messages)
        let theme = AppThemeStore()
        let previousTheme = theme.selectedThemeID
        defer { theme.selectedThemeID = previousTheme }
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture)
            .environment(theme).environment(\.scenePhase, .active))
        hosted.show(controller)
        defer { hosted.close() }
        let first = try await waitForScroll(in: controller.view)
        try await settle(first)
        let heightBefore = first.contentSize.height

        await fixture.visit(other, showing: conversation("Other", turns: 2))
        let between = try await waitForScroll(in: controller.view, replacing: first)
        #expect(first.window == nil)
        theme.selectedThemeID = .caribbeanSunset
        let contentCount = fixture.firstContentCount

        await fixture.visit(chat, showing: messages + [ChatMessage(role: .codex, text: String(repeating: "Written while away.\n\n", count: 4))])
        let returned = try await waitForScroll(in: controller.view, replacing: between)
        try await settle(returned)
        #expect(returned === first)
        #expect(returned.contentSize.height > heightBefore)
        #expect(abs(distanceToLatest(returned)) < 2)
        #expect(fixture.firstContentCount > contentCount)
        recordScreenshot(in: controller.view, named: "returned-chat.png")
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
        defer { hosted.close() }
        let scroll = try await waitForScroll(in: controller.view)
        fixture.request = TranscriptRowRequest(rowID: ChatStreamItem.message(messages[10]).id, anchor: .top, motion: .instant)
        try await settle(scroll)
        #expect(distanceToLatest(scroll) > scroll.bounds.height)

        await fixture.visit(other, showing: conversation("Other", turns: 2))
        let between = try await waitForScroll(in: controller.view, replacing: scroll)
        fixture.request = nil
        await fixture.visit(chat, showing: messages)
        let returned = try await waitForScroll(in: controller.view, replacing: between)
        try await settle(returned)
        #expect(returned === scroll)
        #expect(abs(distanceToLatest(returned)) < 2)

        fixture.request = TranscriptRowRequest(rowID: ChatStreamItem.message(messages[0]).id, anchor: .top, motion: .instant)
        try await settle(returned)
        #expect(distanceToLatest(returned) > returned.bounds.height * 3)
    }

    @Test func theLatestMessageStaysAboveAMessageFieldThatGrows() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        await fixture.visit(address("chat"), showing: conversation("Chat", turns: 8))
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture)
            .environment(AppThemeStore()).environment(\.scenePhase, .active))
        hosted.show(controller)
        defer { hosted.close() }
        let scroll = try await waitForScroll(in: controller.view)
        try await settle(scroll)
        for height in [100.0, 260, 90] as [CGFloat] {
            fixture.composerHeight = height
            try await Task.sleep(for: .milliseconds(60))
            try await settle(scroll)
            #expect(abs(scroll.adjustedContentInset.bottom - height - controller.view.safeAreaInsets.bottom) < 0.5)
            #expect(abs(distanceToLatest(scroll)) < 2)
        }
    }

    private func address(_ thread: String) -> ConversationAddress { ConversationAddress(hostID: UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID(), threadID: thread) }

    private func conversation(_ name: String, turns: Int) -> [ChatMessage] {
        (0..<turns).flatMap { index in [
            ChatMessage(role: .user, text: "\(name) question \(index)"),
            ChatMessage(role: .codex, text: String(repeating: "\(name) answer \(index).\n\n", count: 12))
        ] }
    }

    private func distanceToLatest(_ scroll: UIScrollView) -> CGFloat {
        scroll.contentSize.height - (scroll.contentOffset.y + scroll.bounds.height - scroll.adjustedContentInset.bottom)
    }

    @Test func aShortReturnHasNoSendSpacer() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        await fixture.show([ChatMessage(role: .user, text: "A question that fills at least half the screen width"),
                            ChatMessage(role: .codex, text: "Answer")])
        let theme = AppThemeStore()
        let previousTheme = theme.selectedThemeID
        theme.selectedThemeID = .caribbeanSunset
        defer { theme.selectedThemeID = previousTheme }
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture)
            .environment(theme).environment(\.colorScheme, .light))
        hosted.show(controller)
        defer { hosted.close() }
        let scroll = try await waitForScroll(in: controller.view)
        try await settle(scroll)
        #expect(scroll.contentSize.height < scroll.bounds.height / 2)
        #expect(try userBubbleTop(in: controller.view) > scroll.bounds.height / 2)
    }

    @Test func compactionCompletionAndContinuationKeepTheTranscriptReaderInPlace() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture)
            .environment(AppThemeStore()).environment(\.colorScheme, .light)
            .environment(\.scenePhase, .active)
            .environment(\.appEnergyPolicy, AppEnergyPolicy(isLowPowerModeEnabled: false, thermalState: .nominal)))
        hosted.show(controller)
        defer { hosted.close() }

        let user = ChatMessage(role: .user, text: "Continue working on the design")
        let before = ChatMessage(role: .codex, text: String(repeating: "A long reply keeps the reader above the context divider.\n\n", count: 25))
        await fixture.show([user, before])
        var marker = CompactionMarker(id: "compaction-rendering", compaction:
            ConversationCompaction(turnID: "turn", itemID: "compact", phase: .running))
        fixture.items.append(.compaction(marker))
        let scroll = try await waitForScroll(in: controller.view)
        fixture.request = TranscriptRowRequest(rowID: ChatStreamItem.message(user).id, anchor: .top, motion: .animated)
        try await settle(scroll)
        let offset = scroll.contentOffset.y
        let height = scroll.contentSize.height
        recordScreenshot(in: controller.view, named: "context-compacting.png")

        marker.compaction.phase = .completed
        fixture.items[2] = .compaction(marker)
        try await settle(scroll)
        #expect(abs(scroll.contentOffset.y - offset) < 2, "Completing compaction preserves the reading position")
        #expect(abs(scroll.contentSize.height - height) < 2, "The settled divider keeps the running row’s height")
        recordScreenshot(in: controller.view, named: "context-compacted.png")

        let after = ChatMessage(role: .codex, text: String(repeating: "The conversation continues below the context divider.\n\n", count: 30))
        await fixture.store.prepare([after])
        fixture.items.append(.message(after))
        try await settle(scroll)
        #expect(scroll.contentSize.height > height + 100, "Continuation renders below the divider")
        #expect(abs(scroll.contentOffset.y - offset) < 2, "Continuation keeps the reader above the divider")
        recordScreenshot(in: controller.view, named: "context-compacted-continuation.png")

        let continuationHeight = scroll.contentSize.height
        marker.compaction.requestID = UUID()
        for phase in [ConversationCompaction.Phase.requesting, .running, .completed, .unconfirmed] {
            marker.compaction.phase = phase
            fixture.items[2] = .compaction(marker)
            try await settle(scroll)
            #expect(scroll.contentSize.height >= continuationHeight + ControlMetrics.minimumTarget,
                "Every blocking manual phase must render its Refresh control")
        }
        marker.compaction.phase = .completed
        fixture.items[2] = .compaction(marker)
        try await settle(scroll)
        recordScreenshot(in: controller.view, named: "context-compacted-manual-recovery.png")
        marker.compaction.turnFinished = true
        fixture.items[2] = .compaction(marker)
        try await settle(scroll)
        #expect(abs(scroll.contentSize.height - continuationHeight) < 2,
            "Confirmed completion leaves only the permanent divider")
    }

    private func recordScreenshot(in view: UIView, named name: String) {
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        if let data = image.pngData() { Attachment.record(data, named: name) }
    }

    @Test func sendingFromHistoryFollowsTheEndOfALongMessageAndItsReply() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(controller)
        defer { hosted.close() }

        let earlier = ChatMessage(role: .user, text: "Earlier question")
        let answer = ChatMessage(role: .codex, text: String(repeating: "Earlier answer.\n\n", count: 50))
        await fixture.show([earlier, answer])
        let scroll = try await waitForScroll(in: controller.view)
        fixture.request = TranscriptRowRequest(rowID: ChatStreamItem.message(earlier).id, anchor: .top, motion: .instant)
        try await settle(scroll)
        var gap: CGFloat {
            scroll.contentSize.height - scroll.contentOffset.y - scroll.bounds.height + scroll.adjustedContentInset.bottom
        }
        try #require(gap > scroll.bounds.height)

        let user = ChatMessage(role: .user, text: String(repeating: "A long outgoing message.\n", count: 80))
        await fixture.show([earlier, answer, user])
        fixture.request = TranscriptRowRequest(rowID: TranscriptAnchor.bottom, anchor: .bottom, motion: .animated)
        try await settle(scroll)
        #expect(abs(gap) < 2)
        let reply = ChatMessage(role: .codex, text: String(repeating: "New response.\n\n", count: 30))
        await fixture.show([earlier, answer, user, reply])
        try await settle(scroll)
        #expect(abs(gap) < 2)
        #expect(try container(scroll).follow.isFollowingLatest)
    }

    @Test func aLongJourneyKeepsMountedRowsBoundedAndTheTargetInPlace() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(controller)
        defer { hosted.close() }
        let messages = conversation("Chat", turns: 80)
        await fixture.show(messages)
        let scroll = try await waitForScroll(in: controller.view)
        for index in [0, 144, 60, 0] {
            let id = ChatStreamItem.message(messages[index]).id
            fixture.request = TranscriptRowRequest(rowID: id, anchor: .top, motion: index == 60 ? .instant : .animated)
            try await Task.sleep(for: .milliseconds(500))
            try await settle(scroll)
            #expect(abs(try top(of: id, in: scroll) - scroll.verticalScrollIndicatorInsets.top) < 14)
            #expect(try container(scroll).mountedRowIDs.contains(id))
            #expect(try container(scroll).mountedRowIDs.count < 60)
        }
    }

    @Test func aJumpInterruptedByATouchKeepsTheReaderWhereTheFingerLands() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(controller)
        defer { hosted.close() }
        let messages = conversation("Chat", turns: 20)
        await fixture.show(messages)
        let scroll = try await waitForScroll(in: controller.view)
        fixture.request = TranscriptRowRequest(rowID: ChatStreamItem.message(messages[6]).id, anchor: .top, motion: .instant)
        try await settle(scroll)
        let transcript = try container(scroll)
        transcript.showLatest(animated: true)
        transcript.stopScrollingAndZooming()
        transcript.scrollViewWillBeginDragging(transcript)
        transcript.scrollViewDidEndDragging(transcript, willDecelerate: false)
        #expect(!transcript.follow.isFollowingLatest)
        let reader = try #require(transcript.visibility.visibleRowIDs.first)
        let before = try top(of: reader, in: scroll)
        await fixture.show(messages + conversation("More", turns: 2))
        try await settle(scroll)
        #expect(abs(try top(of: reader, in: scroll) - before) < 1)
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
        defer { hosted.close() }

        let scroll = try await waitForScroll(in: controller.view)
        try await Task.sleep(for: .milliseconds(600))
        try await settle(scroll)
        let visible = try container(scroll).mountedRowIDs
        #expect(!visible.isEmpty)
        let index = try #require(try container(scroll).index)
        #expect(visible.allSatisfy { index.row(for: $0).map { $0.maxY > scroll.bounds.minY && $0.minY < scroll.bounds.maxY } == true })

        drawer.rest(open: false)
        try await Task.sleep(for: .milliseconds(600))
        try await settle(scroll)
        #expect(try container(scroll).mountedRowIDs.count > visible.count)
    }

    @Test func earlierRowsWaitForTheirRenderBeforeMountingAboveTheReader() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let gate = MountRenderGate()
        let fixture = TranscriptScrollFixture(store: RenderedMessageStore { batch in
            await gate.pass()
            var highlighting = SyntaxHighlightCache()
            return batch.map { ($0.id, RenderedMessage.render(text: $0.text, inline: $0.inline, isStreaming: $0.isStreaming,
                previous: $0.previous, highlighting: &highlighting)) }
        })
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(controller)
        defer { hosted.close() }

        let messages = (0..<60).flatMap { index in [
            ChatMessage(role: .user, text: "Question \(index)"),
            ChatMessage(role: .codex, text: String(repeating: "Answer \(index) explains one more detail.\n\n", count: 6)),
        ] }
        await fixture.store.prepare(Array(messages.suffix(2)))
        await gate.close()
        fixture.items = messages.map(ChatStreamItem.message)
        let scroll = try await waitForScroll(in: controller.view)
        try await Task.sleep(for: .milliseconds(600))
        try await settle(scroll)
        let rendered = Set(messages.suffix(2).map { ChatStreamItem.message($0).id })
        #expect(try container(scroll).mountedRowIDs.isSubset(of: rendered), "An unrendered row must not mount")

        await gate.open()
        try await Task.sleep(for: .milliseconds(600))
        try await settle(scroll)
        #expect(try container(scroll).mountedRowIDs.count > 10, "Rendered rows mount once ready")
        #expect(abs(distanceToLatest(scroll)) < 2)
    }

    @Test(arguments: [(800.0, false), (600.0, false), (599.0, true), (200.0, true)])
    func theJumpControlAppearsOnlyBeyondHalfAViewportFromTheLatestAnswer(visibleBottom: Double, showsJump: Bool) {
        #expect(TranscriptLayout.isFarFromLatest(latestEnd: 800, visibleBottom: visibleBottom, viewportHeight: 400) == showsJump)
    }

    @Test func anOlderPageThatFillsInTheTurnAtTheEdgeLeavesTheRowsBelowInPlace() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let fixture = TranscriptScrollFixture()
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture)
            .environment(AppThemeStore()).environment(\.scenePhase, .active))
        hosted.show(controller)
        defer { hosted.close() }
        let turn = conversation("Edge", turns: 1)
        let later = conversation("Later", turns: 10)
        let missing = (0..<3).map { ChatMessage(role: .codex, text: "Step \($0)") }
        await fixture.store.prepare(turn + later + missing)
        fixture.items = [.historyEdge(HistoryEdge(kind: .older, cursor: "in-turn"))] + (turn + later).map(ChatStreamItem.message)
        let scroll = try await waitForScroll(in: controller.view)
        fixture.request = TranscriptRowRequest(rowID: ChatStreamItem.message(turn[0]).id, anchor: .top, motion: .instant)
        try await settle(scroll)
        let reply = ChatStreamItem.message(turn[1]).id
        let before = try top(of: reply, in: scroll)
        let height = loadedHeight(in: scroll)
        fixture.items = [.historyEdge(HistoryEdge(kind: .older, cursor: "older"))] + ([turn[0]] + missing + [turn[1]] + later).map(ChatStreamItem.message)
        try #require(await waitUntil { loadedHeight(in: scroll) > height + 40 })
        try await settle(scroll)
        #expect(abs(try top(of: reply, in: scroll) - before) < 1)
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
        try #require(await waitUntil { container.mountedRowIDs.count == 1 && loadedHeight(in: container) > 6_000 })
        try await settle(container)
        #expect(!probe.isVisible)
        let first = try #require(container.index?.first)
        for (offset, shown) in [(2_900.0, true), (3_400.0, false), (2_400.0, true), (0.0, false)] {
            container.contentOffset.y = first.minY + offset
            #expect(await waitUntil { probe.isVisible == shown })
        }
        #expect(container.visibility.visibleRowIDs == [first.id])
    }

    private func container(_ scroll: UIScrollView) throws -> TranscriptScrollContainer {
        try #require(scroll as? TranscriptScrollContainer)
    }

    private func top(of rowID: String, in scroll: UIScrollView) throws -> CGFloat {
        let row = try #require(try container(scroll).index?.row(for: rowID))
        return row.minY - scroll.contentOffset.y
    }

    private func loadedHeight(in scroll: UIScrollView) -> CGFloat {
        guard let index = (scroll as? TranscriptScrollContainer)?.index, let first = index.first, let last = index.last else { return 0 }
        return last.maxY - first.minY
    }

    private func userBubbleTop(in view: UIView) throws -> CGFloat {
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let cgImage = try #require(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(data: buffer.baseAddress, width: cgImage.width,
                height: cgImage.height, bitsPerComponent: 8, bytesPerRow: cgImage.width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo:
                    CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        }
        // Caribbean Sunset's wide, tinted bubble is distinct from text and the
        // small jump control. Requiring a wide run also excludes corner pixels.
        for y in 0..<cgImage.height {
            let count = (0..<cgImage.width).count { x in
                let offset = (y * cgImage.width + x) * 4
                let red = Int(pixels[offset]), green = Int(pixels[offset + 1]), blue = Int(pixels[offset + 2])
                return red > 170 && red - green > 12 && green - blue > 2
            }
            if count > cgImage.width / 3 { return CGFloat(y) / image.scale }
        }
        throw FixtureError.bubbleNotVisible
    }

    private func waitForScroll(in view: UIView, replacing previous: UIScrollView? = nil) async throws -> UIScrollView {
        for _ in 0..<100 {
            if let scroll = scrollView(in: view), scroll !== previous, scroll.bounds.height > 100, scroll.contentSize.height > 0 { return scroll }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw FixtureError.scrollNotMounted
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }

    private func settle(_ scroll: UIScrollView) async throws {
        // Allow SwiftUI's layout/geometry observations to traverse the run loop.
        // Consecutive identical samples also wait out the finite scroll animations.
        var previous = (CGFloat.nan, CGFloat.nan)
        var stable = 0
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(20))
            scroll.superview?.layoutIfNeeded()
            let current = (scroll.contentOffset.y, loadedHeight(in: scroll))
            stable = abs(current.0 - previous.0) < 0.1 && abs(current.1 - previous.1) < 0.1 ? stable + 1 : 0
            if stable >= 10 { return }
            previous = current
        }
        throw FixtureError.didNotSettle
    }

    private enum FixtureError: Error { case scrollNotMounted, didNotSettle, bubbleNotVisible }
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
    let store: RenderedMessageStore
    private(set) var stream = TranscriptStream.empty
    var items: [ChatStreamItem] {
        get { stream.items }
        set { stream = TranscriptStream(newValue, following: stream) }
    }
    var request: TranscriptRowRequest?
    var showsBottomBar = false
    var conversation: ConversationAddress?
    var composerHeight: CGFloat = 100
    @ObservationIgnored var firstContentCount = 0

    init(store: RenderedMessageStore = RenderedMessageStore()) { self.store = store }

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
            bottomBar: fixture.showsBottomBar ? Color.clear.frame(height: 44) : nil)
            .safeAreaInset(edge: .top) { Text("Transcript rendering test").padding() }
            .safeAreaInset(edge: .bottom, spacing: 0) { Text("Composer").frame(height: fixture.composerHeight) }
    }
}


extension TranscriptScrollRenderingTests {
    @Test(arguments: [0.0, 0.4])
    func anExpandedReadingTargetStaysInPlaceWhenAnOlderPageRevealsAMessage(anchorY: Double) async throws {
        let fixture = HistoryPagingRenderFixture()
        fixture.seed()
        await fixture.publish()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let host = UIHostingController(rootView: HistoryPagingRenderView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(host)
        defer { hosted.close() }
        let scroll = try await waitForScroll(in: host.view)
        fixture.request = TranscriptRowRequest(rowID: "activity-gw-thread-turn-cmd-18", anchor: UnitPoint(x: 0, y: anchorY), motion: .instant)
        try await Task.sleep(for: .milliseconds(1_200))
        try await settle(scroll)
        let reader = "activity-gw-thread-turn-cmd-18"
        let before = (loadedHeight(in: scroll), try top(of: reader, in: scroll))
        let beforeImage = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        Attachment.record(try #require(beforeImage.pngData()), named: "history-before-page.png")
        let action = try #require(fixture.buttonActions.min(by: { $0.value.frame.minY < $1.value.frame.minY })?.value.action)
        action()
        for _ in 0..<100 where fixture.loadCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(fixture.loadCount == 1)
        try await settle(scroll)
        #expect(loadedHeight(in: scroll) - before.0 > 40, "The new message and section must actually change layout")
        #expect(abs(try top(of: reader, in: scroll) - before.1) < 1,
            "The same canonical activity must retain its screen position when content is added above it")
        let snapshot = ConversationProjection.project(fixture.state)
        #expect(snapshot.timelines.contains { $0.isExpanded && $0.events.contains { $0.id == "gw-thread-turn-cmd-18" } })
        #expect(fixture.state.window?.olderEdge == nil)
        #expect(fixture.historyEdgeStatus.isEmpty)
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        Attachment.record(try #require(image.pngData()), named: "history-reading-position.png")
    }
}

@MainActor @Observable
private final class HistoryPagingRenderFixture {
    let readingPosition = TranscriptReadingPosition()
    let rowPresentations = TranscriptRowPresentations()
    let readingScope = UUID()
    var state = ConversationState(conversationID: UUID(), threadID: "thread")
    let store = RenderedMessageStore()
    private(set) var stream = TranscriptStream.empty
    var items: [ChatStreamItem] {
        get { stream.items }
        set { stream = TranscriptStream(newValue, following: stream) }
    }
    var request: TranscriptRowRequest?
    var historyEdgeStatus: [HistoryEdge.Kind: HistoryEdge.Status] = [.older: .failed]
    var loadCount = 0
    @ObservationIgnored var buttonActions: [UUID: PagingTestButtonAction] = [:]

    func load(_ kind: HistoryEdge.Kind) -> Task<Void, Never>? {
        historyEdgeStatus[kind] = .loading
        return Task {
            defer { historyEdgeStatus[kind] = nil; loadCount += 1 }
            prepend()
            await publish()
        }
    }

    func seed() {
        let turn = CodexAppServerV2.Turn(id: "turn", items: [],
            startedAt: 1, completedAt: nil, status: .inProgress, error: nil)
        state.merge(.fixture(wire: (20..<40).reversed().map(command), turns: [turn], older: "before-20"))
        state.merge(.fixture(wire: (10..<20).reversed().map(command), older: "before-10",
            placement: .older("before-20"), base: state.window))
        state.activity(turnID: "turn", active: true)
        if let timeline = ConversationProjection.project(state).timelines.last { state.toggleTimeline(timeline.id) }
    }

    func prepend() {
        let user = CodexAppServerV2.ThreadItemsListResponse.Entry(turnId: "turn",
            item: .userMessage(id: "user", content: [.text(text: "Load and inspect the candidates", textElements: [])]), isComplete: true)
        let progress = CodexAppServerV2.ThreadItemsListResponse.Entry(turnId: "turn",
            item: .agentMessage(id: "progress", text: "The downloads are complete. Inspecting the imported data now."),
            startedAtOrdinal: 9, startedAtMs: 9000, completedAtMs: 9500, isComplete: true)
        let entries = [user] + (0..<9).map(command) + [progress]
        state.merge(.fixture(wire: entries.reversed(), placement: .older("before-10"), base: state.window))
    }

    func publish() async {
        let projected = ConversationProjection.project(state)
        await store.prepare(projected.messages)
        items = projected.items
    }

    private func command(_ index: Int) -> CodexAppServerV2.ThreadItemsListResponse.Entry {
        .init(turnId: "turn", item: .commandExecution(id: "cmd-\(index)", command: "Synthetic command \(index)",
            cwd: "/tmp/fixture", status: .completed, commandActions: [], aggregatedOutput: "Synthetic output \(index)",
            exitCode: 0, durationMs: 100), startedAtOrdinal: Int64(index), startedAtMs: Int64(index * 1000),
            completedAtMs: Int64(index * 1000 + 100), isComplete: true)
    }
}

private struct HistoryPagingRenderView: View {
    let fixture: HistoryPagingRenderFixture
    var body: some View {
        ChatTranscriptView(conversation: nil, stream: fixture.stream, readingPosition: fixture.readingPosition, rowPresentations: fixture.rowPresentations, readingScope: fixture.readingScope, retainedSurfaces: nil, renderedMessages: fixture.store, forkBoundaries: [:], editBases: [:],
            scrollToRow: fixture.request, onFork: { _ in }, onEditAsFork: { _ in }, countChanges: nil, deliveryActions: MessageDeliveryActions(sendNow: nil, edit: { _ in }, remove: { _ in }),
            onToggleTimeline: { _ in }, questionCard: { _ in EmptyView() },
            onBackgroundTap: {}, historyEdgeStatus: fixture.historyEdgeStatus, canPrefetchOlderHistory: true, canLoadHistory: true, onLoadHistory: fixture.load, onShowLatest: {},
            onFirstContent: {}, bottomBar: EmptyView?.none)
            .buttonStyle(PagingTestButtonStyle { id, value in fixture.buttonActions[id] = value })
            .safeAreaInset(edge: .bottom) { Text("Fixture composer").frame(height: 100) }
    }
}


extension TranscriptScrollRenderingTests {
    @Test func aVisibleNewerEdgePagesForwardWithoutResettingToTheLatest() async throws {
        let fixture = NewerEdgeRenderFixture()
        await fixture.publish()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let host = UIHostingController(rootView: NewerEdgeRenderView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(host)
        defer { hosted.close() }
        let scroll = try await waitForScroll(in: host.view)
        for _ in 0..<100 where !fixture.loads.contains(.newer) { try await Task.sleep(for: .milliseconds(10)) }
        try await settle(scroll)
        #expect(fixture.loads.contains(.newer))
        #expect(fixture.latestResets == 0)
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
        defer { hosted.close() }
        let scroll = try await waitForScroll(in: host.view)
        try await Task.sleep(for: .milliseconds(300))
        try await settle(scroll)
        #expect(fixture.attempts == 0, "A read must wait until the model can start it")
        #expect(fixture.started == 0)
        fixture.canLoadHistory = true
        for _ in 0..<100 where fixture.started == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try await settle(scroll)
        #expect(fixture.started == 1)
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

@MainActor @Observable
private final class NewerEdgeRenderFixture {
    let readingPosition = TranscriptReadingPosition()
    let rowPresentations = TranscriptRowPresentations()
    let readingScope = UUID()
    let store = RenderedMessageStore()
    private(set) var stream = TranscriptStream.empty
    var items: [ChatStreamItem] {
        get { stream.items }
        set { stream = TranscriptStream(newValue, following: stream) }
    }
    var loads: [HistoryEdge.Kind] = []
    var latestResets = 0

    func publish() async {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        let entries = (0..<6).reversed().map { index in
            CodexAppServerV2.ThreadItemsListResponse.Entry(turnId: "turn-\(index)",
                item: .agentMessage(id: "reply-\(index)", text: "Loaded reply \(index)"), isComplete: true)
        }
        state.merge(.fixture(wire: entries, newer: "after-5"))
        let projected = ConversationProjection.project(state)
        await store.prepare(projected.messages)
        items = projected.items
    }
}

private struct NewerEdgeRenderView: View {
    let fixture: NewerEdgeRenderFixture
    var body: some View {
        ChatTranscriptView(conversation: nil, stream: fixture.stream, readingPosition: fixture.readingPosition, rowPresentations: fixture.rowPresentations, readingScope: fixture.readingScope, retainedSurfaces: nil, renderedMessages: fixture.store, forkBoundaries: [:], editBases: [:],
            scrollToRow: nil, onFork: { _ in }, onEditAsFork: { _ in }, countChanges: nil, deliveryActions: MessageDeliveryActions(sendNow: nil, edit: { _ in }, remove: { _ in }),
            onToggleTimeline: { _ in }, questionCard: { _ in EmptyView() },
            onBackgroundTap: {}, historyEdgeStatus: [:], canPrefetchOlderHistory: true, canLoadHistory: true,
            onLoadHistory: { fixture.loads.append($0); return nil },
            onShowLatest: { fixture.latestResets += 1 },
            onFirstContent: {}, bottomBar: EmptyView?.none)
            .safeAreaInset(edge: .bottom) { Text("Fixture composer").frame(height: 100) }
    }
}

private struct PagingTestButtonAction {
    let frame: CGRect
    let action: @MainActor () -> Void
}

/// The fixture records public PrimitiveButtonStyle configuration actions. Unlike
/// an external UI runner, an in-process test cannot query offscreen SwiftUI AX nodes.
private struct PagingTestButtonStyle: PrimitiveButtonStyle {
    let record: @MainActor (UUID, PagingTestButtonAction?) -> Void
    func makeBody(configuration: Configuration) -> some View {
        CapturedButton(configuration: configuration, record: record)
    }
    private struct CapturedButton: View {
        let configuration: PrimitiveButtonStyleConfiguration
        let record: @MainActor (UUID, PagingTestButtonAction?) -> Void
        @State private var id = UUID()
        var body: some View {
            configuration.label
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { _, frame in
                    record(id, .init(frame: frame, action: { configuration.trigger() }))
                }
                .onDisappear { record(id, nil) }
        }
    }
}

private actor MountRenderGate {
    private var isOpen = true
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        if !isOpen { await withCheckedContinuation { waiters.append($0) } }
    }

    func close() { isOpen = false }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

extension TranscriptScrollRenderingTests {
    @Test(arguments: zip([24, 18], [0.5, 0.9]))
    func aReaderBetweenTwoLongRepliesStaysInPlaceWhenAnEarlierBatchMounts(paragraphs: Int, boundary: Double) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let gate = MountRenderGate()
        let fixture = TranscriptScrollFixture(store: RenderedMessageStore { batch in
            await gate.pass()
            var highlighting = SyntaxHighlightCache()
            return batch.map { ($0.id, RenderedMessage.render(text: $0.text, inline: $0.inline, isStreaming: $0.isStreaming,
                previous: $0.previous, highlighting: &highlighting)) }
        })
        let controller = UIHostingController(rootView: TranscriptScrollFixtureView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(controller)
        defer { hosted.close() }

        let replies = (0..<24).map { longReply($0, paragraphs: paragraphs) }
        let items = replies.map(ChatStreamItem.message)
        let opening = replies.count - 4
        await fixture.store.prepare(Array(replies[opening...]))
        await gate.close()
        fixture.items = items
        let scroll = try await waitForScroll(in: controller.view)
        try await settle(scroll)
        fixture.request = TranscriptRowRequest(rowID: items[opening].id, anchor: .bottom, motion: .instant)
        try await Task.sleep(for: .milliseconds(700))
        try await settle(scroll)
        let viewport = scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom
        let straddling = scroll.contentOffset.y + viewport * (1 - boundary)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: straddling), animated: false)
        try await settle(scroll)
        #expect(abs(scroll.contentOffset.y - straddling) < 1)
        let mounted = try container(scroll).mountedRowIDs
        let visible = try container(scroll).visibility.visibleRowIDs
        let before = try Dictionary(uniqueKeysWithValues: visible.map { ($0, try top(of: $0, in: scroll)) })

        await gate.open()
        try await Task.sleep(for: .milliseconds(600))
        try await settle(scroll)
        #expect(try container(scroll).mountedRowIDs.count > mounted.count, "Earlier replies must mount above the resting reader")
        for (id, y) in before {
            #expect(abs(try top(of: id, in: scroll) - y) < 1, "A reader resting between two partly visible replies must not move")
        }
    }

    @Test(arguments: [false, true])
    func anOlderPageWaitsAboveAFullyMountedWindowAndMountsWithoutMovingTheReader(reachesThreadStart: Bool) async throws {
        let fixture = OlderPageRenderFixture(pageReachesThreadStart: reachesThreadStart)
        await fixture.seed()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let host = UIHostingController(rootView: OlderPageRenderView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(host)
        defer { hosted.close() }
        let scroll = try await waitForScroll(in: host.view)
        try await Task.sleep(for: .milliseconds(600))
        fixture.request = TranscriptRowRequest(rowID: ChatStreamItem.message(fixture.window[0]).id, anchor: .top, motion: .instant)
        try await Task.sleep(for: .milliseconds(1_200))
        try await settle(scroll)
        let reader = ChatStreamItem.message(fixture.window[0]).id
        let before = try top(of: reader, in: scroll)

        await fixture.gate.close()
        let retry = try #require(fixture.buttonActions.min(by: { $0.value.frame.minY < $1.value.frame.minY })?.value.action)
        retry()
        for _ in 0..<100 where fixture.loadCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(fixture.loadCount == 1)
        try await Task.sleep(for: .milliseconds(300))
        try await settle(scroll)
        let page = Set(fixture.page.map { ChatStreamItem.message($0).id })
        #expect(try container(scroll).mountedRowIDs.isDisjoint(with: page), "An older page mounts only once its messages render")
        #expect(abs(try top(of: reader, in: scroll) - before) < 1)

        await fixture.gate.open()
        try await Task.sleep(for: .milliseconds(600))
        try await settle(scroll)
        #expect(try !container(scroll).mountedRowIDs.isDisjoint(with: page), "The page's replies must mount above the reader once rendered")
        #expect(abs(try top(of: reader, in: scroll) - before) < 1, "Mounting the page must not move the reader")
    }

    @Test func olderPagesKeepLoadingAboveARestingReaderUntilTheThreadStart() async throws {
        let fixture = ChainedPagesRenderFixture()
        await fixture.seed()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let host = UIHostingController(rootView: ChainedPagesRenderView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(host)
        defer { hosted.close() }
        let scroll = try await waitForScroll(in: host.view)
        try await Task.sleep(for: .milliseconds(600))
        fixture.request = TranscriptRowRequest(rowID: ChatStreamItem.message(fixture.replies[8]).id, anchor: .top, motion: .instant)
        try await Task.sleep(for: .milliseconds(700))
        try await settle(scroll)
        let reader = ChatStreamItem.message(fixture.replies[8]).id
        let before = (loadedHeight(in: scroll), try top(of: reader, in: scroll))

        fixture.historyEdgeStatus = [:]
        for _ in 0..<300 where fixture.loadCount < fixture.pages.count { try await Task.sleep(for: .milliseconds(10)) }
        #expect(fixture.loadCount == fixture.pages.count, "Each settled page must demand the next while the backlog is short")
        try await Task.sleep(for: .milliseconds(1_500))
        try await settle(scroll)
        #expect(loadedHeight(in: scroll) - before.0 > 400, "Every page must be placed above the resting reader")
        #expect(abs(try top(of: reader, in: scroll) - before.1) < 1, "Paging above the reader must not move it")
    }

    @Test func aHistoryWindowWithoutRoomPagesOnlyFromAVisibleEdge() async throws {
        let fixture = ChainedPagesRenderFixture()
        fixture.canPrefetchOlderHistory = false
        await fixture.seed()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let host = UIHostingController(rootView: ChainedPagesRenderView(fixture: fixture).environment(AppThemeStore()))
        hosted.show(host)
        defer { hosted.close() }
        let scroll = try await waitForScroll(in: host.view)
        try await Task.sleep(for: .milliseconds(600))
        fixture.request = TranscriptRowRequest(rowID: ChatStreamItem.message(fixture.replies[10]).id, anchor: .top, motion: .instant)
        try await Task.sleep(for: .milliseconds(700))
        try await settle(scroll)
        fixture.historyEdgeStatus = [:]
        try await Task.sleep(for: .milliseconds(500))
        #expect(fixture.loadCount == 0, "Background paging must never make the window evict the latest history")
    }
}

@MainActor @Observable
private final class ChainedPagesRenderFixture {
    let readingPosition = TranscriptReadingPosition()
    let rowPresentations = TranscriptRowPresentations()
    let readingScope = UUID()
    let store = RenderedMessageStore()
    let pages = (0..<4).map { page in (0..<6).map { longReply(100 + page * 6 + $0, paragraphs: 2) } }
    var replies = (0..<12).map { longReply($0, paragraphs: 2) }
    private(set) var stream = TranscriptStream.empty
    var items: [ChatStreamItem] {
        get { stream.items }
        set { stream = TranscriptStream(newValue, following: stream) }
    }
    var request: TranscriptRowRequest?
    var historyEdgeStatus: [HistoryEdge.Kind: HistoryEdge.Status] = [.older: .failed]
    var canPrefetchOlderHistory = true
    var loadCount = 0

    func seed() async {
        await store.prepare(replies)
        publish()
    }

    func load(_ kind: HistoryEdge.Kind) -> Task<Void, Never>? {
        guard loadCount < pages.count else { return nil }
        historyEdgeStatus[kind] = .loading
        let page = pages[pages.count - 1 - loadCount]
        loadCount += 1
        return Task {
            await store.prepare(page)
            replies = page + replies
            publish()
            historyEdgeStatus[kind] = nil
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func publish() {
        let edge: [ChatStreamItem] = loadCount < pages.count ? [.historyEdge(HistoryEdge(kind: .older, cursor: "page-\(loadCount)"))] : []
        items = edge + replies.map(ChatStreamItem.message)
    }
}

private struct ChainedPagesRenderView: View {
    let fixture: ChainedPagesRenderFixture
    var body: some View {
        ChatTranscriptView(conversation: nil, stream: fixture.stream, readingPosition: fixture.readingPosition, rowPresentations: fixture.rowPresentations, readingScope: fixture.readingScope, retainedSurfaces: nil, renderedMessages: fixture.store, forkBoundaries: [:], editBases: [:],
            scrollToRow: fixture.request, onFork: { _ in }, onEditAsFork: { _ in }, countChanges: nil, deliveryActions: MessageDeliveryActions(sendNow: nil, edit: { _ in }, remove: { _ in }),
            onToggleTimeline: { _ in }, questionCard: { _ in EmptyView() },
            onBackgroundTap: {}, historyEdgeStatus: fixture.historyEdgeStatus, canPrefetchOlderHistory: fixture.canPrefetchOlderHistory, canLoadHistory: true, onLoadHistory: fixture.load, onShowLatest: {},
            onFirstContent: {}, bottomBar: EmptyView?.none)
            .safeAreaInset(edge: .bottom) { Text("Fixture composer").frame(height: 100) }
    }
}

private func longReply(_ index: Int, paragraphs: Int) -> ChatMessage {
    ChatMessage(role: .codex, text: String(repeating: "Reply \(index) keeps explaining the design in more detail.\n\n", count: paragraphs))
}

@MainActor @Observable
private final class OlderPageRenderFixture {
    let readingPosition = TranscriptReadingPosition()
    let rowPresentations = TranscriptRowPresentations()
    let readingScope = UUID()
    let gate: MountRenderGate
    let store: RenderedMessageStore
    let window = (4..<7).map { longReply($0, paragraphs: 24) }
    let page = (0..<4).map { longReply($0, paragraphs: 24) }
    private(set) var stream = TranscriptStream.empty
    var items: [ChatStreamItem] {
        get { stream.items }
        set { stream = TranscriptStream(newValue, following: stream) }
    }
    var request: TranscriptRowRequest?
    let historyEdgeStatus: [HistoryEdge.Kind: HistoryEdge.Status] = [.older: .failed]
    var loadCount = 0
    @ObservationIgnored var buttonActions: [UUID: PagingTestButtonAction] = [:]
    private let pageReachesThreadStart: Bool

    init(pageReachesThreadStart: Bool) {
        self.pageReachesThreadStart = pageReachesThreadStart
        let gate = MountRenderGate()
        self.gate = gate
        store = RenderedMessageStore { batch in
            await gate.pass()
            var highlighting = SyntaxHighlightCache()
            return batch.map { ($0.id, RenderedMessage.render(text: $0.text, inline: $0.inline, isStreaming: $0.isStreaming,
                previous: $0.previous, highlighting: &highlighting)) }
        }
    }

    func seed() async {
        await store.prepare(window)
        items = [.historyEdge(HistoryEdge(kind: .older, cursor: "before-window"))] + window.map(ChatStreamItem.message)
    }

    func load(_ kind: HistoryEdge.Kind) -> Task<Void, Never>? {
        loadCount += 1
        guard loadCount == 1 else { return nil }
        let earlier: [ChatStreamItem] = pageReachesThreadStart ? [] : [.historyEdge(HistoryEdge(kind: .older, cursor: "before-page"))]
        items = earlier + (page + window).map(ChatStreamItem.message)
        return Task {}
    }
}

private struct OlderPageRenderView: View {
    let fixture: OlderPageRenderFixture
    var body: some View {
        ChatTranscriptView(conversation: nil, stream: fixture.stream, readingPosition: fixture.readingPosition, rowPresentations: fixture.rowPresentations, readingScope: fixture.readingScope, retainedSurfaces: nil, renderedMessages: fixture.store, forkBoundaries: [:], editBases: [:],
            scrollToRow: fixture.request, onFork: { _ in }, onEditAsFork: { _ in }, countChanges: nil, deliveryActions: MessageDeliveryActions(sendNow: nil, edit: { _ in }, remove: { _ in }),
            onToggleTimeline: { _ in }, questionCard: { _ in EmptyView() },
            onBackgroundTap: {}, historyEdgeStatus: fixture.historyEdgeStatus, canPrefetchOlderHistory: true, canLoadHistory: true, onLoadHistory: fixture.load, onShowLatest: {},
            onFirstContent: {}, bottomBar: EmptyView?.none)
            .buttonStyle(PagingTestButtonStyle { id, value in fixture.buttonActions[id] = value })
            .safeAreaInset(edge: .bottom) { Text("Fixture composer").frame(height: 100) }
    }
}
