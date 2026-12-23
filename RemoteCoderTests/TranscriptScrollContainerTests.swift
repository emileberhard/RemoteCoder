import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

extension TranscriptScrollRenderingTests {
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

    @Test(arguments: [9, 14, 19, 24, 29, 34, 39, 44])
    func anUnchangedListStaysWhereTheReaderLeavesIt(count: Int) async throws {
        let list = try await HostedList(messages: (0..<count).map {
            ChatMessage(role: .codex, text: String(repeating: "Message \($0) ", count: 1 + $0 * 7 % 40))
        })
        defer { list.close() }
        var growths = 0
        list.container.events.followedGrowth = { growths += 1 }
        for distance in [40, 90, 140, 190, 240, 290] as [CGFloat] {
            list.container.scrollViewWillBeginDragging(list.container)
            list.container.contentOffset.y -= distance
            list.container.scrollViewDidEndDragging(list.container, willDecelerate: false)
            list.container.layoutIfNeeded()
            #expect(list.container.follow.waitsForGrowth)
            list.container.showLatest(animated: false)
        }
        #expect(growths == 0)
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
}

@MainActor
private final class HostedList {
    let container = TranscriptScrollContainer()
    let store = RenderedMessageStore()
    let messages: [ChatMessage]
    private let hosted: HostedWindow
    private let presentations = TranscriptRowPresentations()
    private let themes = AppThemeStore()

    init(messages: [ChatMessage]) async throws {
        self.messages = messages
        hosted = HostedWindow(scene: try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        await store.prepare(messages)
        let controller = UIViewController()
        controller.view.addSubview(container)
        hosted.show(controller)
        container.frame = controller.view.bounds
        show(messages)
        container.layoutIfNeeded()
        try #require(container.restsAtLatest)
    }

    func show(_ messages: some Sequence<ChatMessage>) { show(messages.map(ChatStreamItem.message)) }

    func show(_ items: [ChatStreamItem]) {
        var environment = EnvironmentValues()
        environment.transcriptScroll = container
        container.setRows(items.flatMap(TranscriptRow.make).map {
            TranscriptRowInputs(row: $0, isForkable: false, isEditable: false, countsChanges: false, edgeStatus: nil, canSendQueuedMessage: false)
        }, presentations: presentations, renderedMessages: store, reservedBottom: 0, animatesChanges: false, environment: environment,
           environmentInputs: TranscriptHostEnvironment(environment, themeStore: themes, codeExportPresenter: nil)) { [store] input in
            AnyView(Text(input.row.message.map { store[$0.id]?.sourceText.prefix(400) ?? "" } ?? ""))
        }
    }

    func close() {
        hosted.close()
        store.retire()
    }
}
