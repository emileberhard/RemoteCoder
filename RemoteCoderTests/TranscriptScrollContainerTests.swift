import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

extension TranscriptScrollRenderingTests {
    @Test func aBatchOfMeasurementsMovesOnlyRowsBeyondEachChange() throws {
        let rows = (0..<7).map { (position: Int) -> TranscriptRowIndex.Row in
            let role: TranscriptRowIndex.Row.Role = position == 6 ? .bottom : .reading
            return TranscriptRowIndex.Row(id: String(position), role: role, startsTurn: false, mountCost: 1,
                                          minY: CGFloat(position - 3) * 32, height: 20)
        }
        var index = try #require(TranscriptRowIndex(rows: rows, bounds: CGRect(x: 0, y: -96, width: 300, height: 224),
                                                    following: nil))
        let resized = index.resize(["1": 10, "2": 25.2, "3": 21, "5": 30], keeping: "3", scale: 2)
        try #require(resized)
        let positions = rows.compactMap { index.row(for: $0.id)?.minY }
        #expect(positions == [-91.5, -59.5, -37.5, 0, 33, 65, 107])
        #expect(index.latestEnd == 95)
        #expect(index.rowID(at: -13) == "2")
        #expect(index.rowID(at: 100) == nil)
    }

    @Test func theOlderEdgeTracksTheViewportWithinTheOpenRange() async throws {
        let list = try await HostedList(messages: conversation("Chat", turns: 10))
        defer { list.close() }
        let edge = ChatStreamItem.historyEdge(HistoryEdge(kind: .older, cursor: "older"))
        list.show([edge] + list.messages.map(ChatStreamItem.message))
        let container = list.container
        container.reveal(edge.id, anchor: .top, animated: false)
        container.preparesAhead = false
        container.scrollViewWillBeginDragging(container)
        for distance in [60, 120] as [CGFloat] {
            container.contentOffset.y = -container.contentInset.top + distance
            container.layoutIfNeeded()
            #expect(list.controller.children.contains { abs($0.view.frame.minY - container.bounds.midY) < 1 })
        }
    }

    @Test func aJumpToAnUnrenderedMessageEndsOnItOnceItsRealHeightIsKnown() async throws {
        let list = try await HostedList(messages: (0..<40).map { ChatMessage(role: .codex, text: "Message \($0)") })
        defer { list.close() }
        let folded = ChatMessage(role: .codex, text: "```\n" + String(repeating: "let line = 1\n", count: 400) + "```")
        list.show(Array(list.messages.prefix(5)) + [folded] + Array(list.messages.suffix(35)))
        let target = ChatStreamItem.message(folded).id
        list.container.reveal(target, anchor: .center, animated: false)
        await list.store.prepare([folded])
        try #require(await waitUntil { list.container.mountedRowIDs.contains(target) })
        list.container.layoutIfNeeded()
        let row = try #require(list.container.index?.row(for: target))
        #expect(abs((row.minY + row.maxY) / 2 - list.container.bounds.midY) < 1)
        #expect(!list.container.follow.isFollowingLatest)
    }

    @Test func aJumpToAMessageThatHasNotArrivedWaitsForItAndKeepsFollowing() async throws {
        let list = try await HostedList(messages: (0..<40).map { ChatMessage(role: .codex, text: "Message \($0)") })
        defer { list.close() }
        let earlier = ChatMessage(role: .codex, text: "Earlier")
        await list.store.prepare([earlier])
        list.container.reveal(ChatStreamItem.message(earlier).id, anchor: .top, animated: false)
        #expect(list.container.follow.isFollowingLatest)
        list.show([earlier] + list.messages)
        list.container.layoutIfNeeded()
        let row = try #require(list.container.index?.row(for: ChatStreamItem.message(earlier).id))
        #expect(list.container.bounds.intersects(CGRect(x: 0, y: row.minY, width: 1, height: row.maxY - row.minY)))
        #expect(!list.container.follow.isFollowingLatest)
    }

    @Test func aShorterWindowKeepsTheLatestMessageInView() async throws {
        let list = try await HostedList(messages: (0..<40).map { ChatMessage(role: .codex, text: "Message \($0)") })
        defer { list.close() }
        list.container.frame.size.height -= 200
        list.container.layoutIfNeeded()
        let latest = try #require(list.container.index?.last)
        #expect(latest.maxY <= list.container.bounds.maxY)
        #expect(latest.minY > list.container.bounds.minY)

        var reply = list.messages[39]
        reply.text = String(repeating: "A longer reply. ", count: 20)
        let earlier = conversation("Earlier", turns: 4)
        await list.store.prepare(earlier + [reply])
        list.show(earlier + list.messages.dropLast() + [reply])
        list.container.layoutIfNeeded()
        #expect(list.container.restsAtLatest)
        list.container.setInsets(UIEdgeInsets(top: 0, left: 0, bottom: 200, right: 0), animation: nil)
        list.container.layoutIfNeeded()
        #expect(list.container.restsAtLatest)
    }

    @Test func aRowThatLeavesTheEndDoesNotPullTheReaderDown() async throws {
        let list = try await HostedList(messages: (0..<40).map { ChatMessage(role: .codex, text: "Message \($0)") })
        defer { list.close() }
        var growths = 0
        list.container.events.followedGrowth = { growths += 1 }
        list.container.scrollViewWillBeginDragging(list.container)
        list.container.contentOffset.y -= 40
        list.container.scrollViewDidEndDragging(list.container, willDecelerate: false)
        list.container.layoutIfNeeded()
        try #require(list.container.follow.waitsForGrowth)
        list.show(list.messages.dropLast())
        list.container.layoutIfNeeded()
        #expect(growths == 0)
        list.show(list.messages.dropLast() + [ChatMessage(role: .codex, text: "Next")])
        list.container.layoutIfNeeded()
        #expect(growths == 1)
    }

    @Test(arguments: [14, 15, 18])
    func onlyNewContentPullsTheReaderDown(count: Int) async throws {
        var messages = (0..<count).map { ChatMessage(role: .codex, text: String(repeating: "Message \($0) ", count: 1 + $0 * 7 % 40)) }
        let list = try await HostedList(messages: messages, opened: 6, lastHeight: 1402 + 1 / 3.0)
        defer { list.close() }
        list.show(messages)
        list.container.layoutIfNeeded()
        var growths = 0
        list.container.events.followedGrowth = { growths += 1 }
        for distance in [40, 90, 140, 190, 240, 290] as [CGFloat] {
            list.container.showLatest(animated: false)
            list.container.scrollViewWillBeginDragging(list.container)
            list.container.contentOffset.y -= distance
            list.container.scrollViewDidEndDragging(list.container, willDecelerate: false)
            list.container.layoutIfNeeded()
            #expect(list.container.follow.waitsForGrowth)
        }
        #expect(growths == 0)
        messages[count - 1].text += "more"
        list.lastHeight = 1420
        list.show(messages)
        list.container.layoutIfNeeded()
        #expect(growths == 1)
    }

    @Test func aTurnsMissingMiddleIsReadWhenItComesIntoView() async throws {
        let list = try await HostedList(messages: (0..<6).map { ChatMessage(role: .codex, text: "Message \($0)") })
        defer { list.close() }
        var demanded: Set<HistoryEdge.Kind> = []
        list.container.events.needsHistory = { demanded.insert($0) }
        let gap = HistoryEdge(kind: .reload(turnID: "long"), cursor: nil)
        list.show([.historyEdge(gap)] + list.messages.map(ChatStreamItem.message))
        list.container.layoutIfNeeded()
        list.container.reveal(ChatStreamItem.historyEdge(gap).id, anchor: .top, animated: false)
        #expect(demanded == [.reload(turnID: "long")])
        demanded.removeAll()
        list.show(list.messages.map(ChatStreamItem.message) + [.historyEdge(HistoryEdge(kind: .newer, cursor: "newer"))])
        list.container.layoutIfNeeded()
        #expect(demanded == [.newer])
    }

    @Test func aRowBehindTheKeyboardIsNotVisible() async throws {
        let list = try await HostedList(messages: (0..<40).map { ChatMessage(role: .codex, text: "Message \($0)") })
        defer { list.close() }
        list.container.reveal(ChatStreamItem.message(list.messages[10]).id, anchor: .top, animated: false)
        list.container.layoutIfNeeded()
        let before = list.container.visibility.visibleRowIDs
        let height = list.container.visibility.readingHeight
        list.container.setInsets(UIEdgeInsets(top: 0, left: 0, bottom: 300, right: 0), animation: nil)
        list.container.layoutIfNeeded()
        #expect(list.container.visibility.visibleRowIDs.isStrictSubset(of: before))
        #expect(list.container.visibility.readingHeight == height - 300)
        let covered = CGRect(x: 0, y: list.container.bounds.height - 100, width: 100, height: 50)
        #expect(!list.container.shows(list.container.superview?.convert(covered, to: nil) ?? covered))
    }

    @Test func aShortReturnHasNoSendSpacer() async throws {
        let list = try await HostedList(messages: [ChatMessage(role: .user, text: "Question"), ChatMessage(role: .codex, text: "Answer")])
        defer { list.close() }
        let height = list.container.bounds.height
        #expect(list.container.contentSize.height < height / 2)
        #expect(try list.top(of: list.messages[0]) > height / 2)
    }

    @Test func aLongJourneyKeepsMountedRowsBoundedAndTheTargetInPlace() async throws {
        let list = try await HostedList(messages: conversation("Chat", turns: 80))
        defer { list.close() }
        for index in [0, 144, 60, 0] {
            let target = list.messages[index]
            list.container.reveal(ChatStreamItem.message(target).id, anchor: .top, animated: false)
            list.container.layoutIfNeeded()
            #expect(abs(try list.top(of: target)) < 14)
            #expect(list.container.mountedRowIDs.contains(ChatStreamItem.message(target).id))
            #expect(list.container.mountedRowIDs.count < 60)
        }
    }

    @Test func aJumpInterruptedByATouchKeepsTheReaderWhereTheFingerLands() async throws {
        let list = try await HostedList(messages: conversation("Chat", turns: 20))
        defer { list.close() }
        let more = conversation("More", turns: 2)
        await list.store.prepare(more)
        list.container.reveal(ChatStreamItem.message(list.messages[6]).id, anchor: .top, animated: false)
        list.container.showLatest(animated: true)
        list.container.stopScrollingAndZooming()
        list.container.scrollViewWillBeginDragging(list.container)
        list.container.scrollViewDidEndDragging(list.container, willDecelerate: false)
        list.container.layoutIfNeeded()
        #expect(!list.container.follow.isFollowingLatest)
        let before = try list.visibleTops()
        list.show(list.messages + more)
        list.container.layoutIfNeeded()
        try list.expectUnmoved(before)
    }

    @Test func anOlderPageThatFillsInTheTurnAtTheEdgeLeavesTheRowsBelowInPlace() async throws {
        let turn = conversation("Edge", turns: 1)
        let later = conversation("Later", turns: 10)
        let list = try await HostedList(messages: turn + later)
        defer { list.close() }
        var step = ChatMessage(role: .codex, text: String(repeating: "A step with many details. ", count: 14))
        let steer = ChatMessage(role: .user, text: "Steer")
        await list.store.prepare([step, steer])
        list.show([.historyEdge(HistoryEdge(kind: .older, cursor: "in-turn"))] + list.messages.map(ChatStreamItem.message))
        list.container.layoutIfNeeded()
        list.container.reveal(ChatStreamItem.message(turn[0]).id, anchor: .top, animated: false)
        list.container.layoutIfNeeded()

        let prompt = try list.top(of: turn[0])
        var before = try list.top(of: turn[1])
        let edge = ChatStreamItem.historyEdge(HistoryEdge(kind: .older, cursor: "older"))
        list.show([edge] + ([turn[0], step, steer, turn[1]] + later).map(ChatStreamItem.message))
        list.container.layoutIfNeeded()
        #expect(try list.top(of: turn[0]) < prompt - 80)
        #expect(abs(try list.top(of: turn[1]) - before) < 1)

        list.container.reveal(ChatStreamItem.message(turn[1]).id, anchor: .top, animated: false)
        try #require(await waitUntil { list.container.mountedRowIDs.contains(ChatStreamItem.message(step).id) })
        list.container.layoutIfNeeded()
        before = try list.top(of: turn[1])
        let tall = try list.top(of: step)
        step.text = "Short"
        await list.store.prepare([step])
        list.show([edge] + ([turn[0], step, steer, turn[1]] + later).map(ChatStreamItem.message))
        list.container.layoutIfNeeded()
        #expect(try list.top(of: step) > tall + 40)
        #expect(abs(try list.top(of: turn[1]) - before) < 1)
    }

    @Test(arguments: [false, true])
    func anOlderPageWaitsAboveAFullyMountedWindowAndMountsWithoutMovingTheReader(reachesThreadStart: Bool) async throws {
        func replies(_ indices: Range<Int>) -> [ChatMessage] {
            indices.map { ChatMessage(role: .codex, text: String(repeating: "Reply \($0) keeps explaining the design in more detail.\n\n", count: 24)) }
        }
        let window = replies(4..<7)
        let page = replies(0..<4)
        let list = try await HostedList(messages: window)
        defer { list.close() }
        list.show([.historyEdge(HistoryEdge(kind: .older, cursor: "before-window"))] + window.map(ChatStreamItem.message))
        list.container.layoutIfNeeded()
        list.container.reveal(ChatStreamItem.message(window[1]).id, anchor: .top, animated: false)
        list.container.contentOffset.y -= 150
        list.container.layoutIfNeeded()
        let before = try list.visibleTops()
        try #require(before.count > 1)

        let earlier: [ChatStreamItem] = reachesThreadStart ? [] : [.historyEdge(HistoryEdge(kind: .older, cursor: "before-page"))]
        list.show(earlier + (page + window).map(ChatStreamItem.message))
        list.container.layoutIfNeeded()
        let pageIDs = Set(page.map { ChatStreamItem.message($0).id })
        #expect(list.container.mountedRowIDs.isDisjoint(with: pageIDs))
        try list.expectUnmoved(before)

        await list.store.prepare(page)
        list.container.setNeedsLayout()
        #expect(await waitUntil { !list.container.mountedRowIDs.isDisjoint(with: pageIDs) })
        list.container.layoutIfNeeded()
        try list.expectUnmoved(before)
    }

    @Test func aHistoryWindowWithoutRoomPagesOnlyFromAVisibleEdge() async throws {
        let list = try await HostedList(messages: conversation("Chat", turns: 20))
        defer { list.close() }
        let page = conversation("Page", turns: 2)
        await list.store.prepare(page)
        var demanded: Set<HistoryEdge.Kind> = []
        list.container.events.needsHistory = { demanded.insert($0) }
        func rest(at message: ChatMessage) {
            list.container.reveal(ChatStreamItem.message(message).id, anchor: .top, animated: false)
            list.container.setNeedsLayout()
            list.container.layoutIfNeeded()
        }
        list.container.hasHistoryRoom = false
        list.show([.historyEdge(HistoryEdge(kind: .older, cursor: "first"))] + list.messages.map(ChatStreamItem.message))
        list.container.layoutIfNeeded()
        rest(at: list.messages[20])
        #expect(demanded.isEmpty)
        rest(at: list.messages[0])
        #expect(demanded == [.older])

        rest(at: list.messages[20])
        demanded.removeAll()
        list.container.hasHistoryRoom = true
        list.container.layoutIfNeeded()
        #expect(demanded == [.older])
        demanded.removeAll()
        list.show([.historyEdge(HistoryEdge(kind: .older, cursor: "second"))] + (page + list.messages).map(ChatStreamItem.message))
        list.container.layoutIfNeeded()
        #expect(demanded == [.older])
    }
}

@MainActor
private final class HostedList {
    let container = TranscriptScrollContainer()
    let controller = UIViewController()
    let store = RenderedMessageStore()
    let messages: [ChatMessage]
    var lastHeight: CGFloat?
    private let hosted: HostedWindow
    private let presentations = TranscriptRowPresentations()
    private let projection = TranscriptRowProjection()
    private var stream = TranscriptStream.empty
    private let themes = AppThemeStore()

    init(messages: [ChatMessage], opened: Int? = nil, lastHeight: CGFloat? = nil) async throws {
        self.messages = messages
        self.lastHeight = lastHeight
        hosted = HostedWindow(scene: try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        await store.prepare(messages)
        controller.view.addSubview(container)
        hosted.show(controller)
        container.frame = controller.view.bounds
        show(messages.suffix(opened ?? messages.count))
        container.layoutIfNeeded()
        try #require(container.restsAtLatest)
    }

    func show(_ messages: some Sequence<ChatMessage>) { show(messages.map(ChatStreamItem.message)) }

    func show(_ items: [ChatStreamItem]) {
        var environment = EnvironmentValues()
        environment.transcriptScroll = container
        environment.appEnergyPolicy = AppEnergyPolicy(isLowPowerModeEnabled: false, thermalState: .nominal)
        stream = TranscriptStream(items, following: stream)
        container.setRows(projection.rows(for: stream).map {
            TranscriptRowInputs(row: $0, isForkable: false, isEditable: false, countsChanges: false, edgeStatus: nil, canSendQueuedMessage: false)
        }, presentations: presentations, renderedMessages: store, reservedBottom: 0, animatesChanges: false, environment: environment,
           environmentInputs: TranscriptHostEnvironment(environment, themeStore: themes, codeExportPresenter: nil)) { [store, lastHeight, lastID = messages.last?.id] input in
            AnyView(Text(input.row.message.map { store[$0.id]?.sourceText.prefix(400) ?? "" } ?? "")
                .frame(height: input.row.message?.id == lastID ? lastHeight : nil))
        }
    }

    func top(of message: ChatMessage) throws -> CGFloat { try top(of: ChatStreamItem.message(message).id) }

    func visibleTops() throws -> [String: CGFloat] {
        try Dictionary(uniqueKeysWithValues: container.visibility.visibleRowIDs.map { ($0, try top(of: $0)) })
    }

    func expectUnmoved(_ tops: [String: CGFloat], sourceLocation: SourceLocation = #_sourceLocation) throws {
        for (id, top) in tops { #expect(abs(try self.top(of: id) - top) < 1, sourceLocation: sourceLocation) }
    }

    private func top(of rowID: String) throws -> CGFloat {
        try #require(container.index?.row(for: rowID)).minY - container.contentOffset.y
    }

    func close() {
        hosted.close()
        store.retire()
    }
}
