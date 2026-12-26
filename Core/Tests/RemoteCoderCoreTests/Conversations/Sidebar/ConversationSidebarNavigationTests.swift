import Foundation
import Testing
@testable import RemoteCoderCore

struct ConversationSidebarNavigationTests {
    private let book = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    @Test func plainKeysCountOnlyChatsButWalkEveryVisibleConversation() {
        let expanded = ConversationSectionSummary(fold: .expanded, rowCount: 1, unreadCount: 0, liveActivity: nil)
        let folded = ConversationSectionSummary(fold: .folded, rowCount: 1, unreadCount: 0, liveActivity: nil)
        let items: [ConversationSidebarItem] = [
            .pinnedHeader(expanded), .row(sidebarRow("pin")), .automationsHeader(folded),
            .chatsHeader, .row(sidebarRow("first")), .row(sidebarRow("second")), .settledHeader(expanded), .row(sidebarRow("done")),
        ]
        func target(_ input: String, from current: String) -> String? {
            ConversationSidebarNavigation.Key(input: input, up: "↑", down: "↓")?
                .destination(from: address(current), in: items)?.threadID
        }
        #expect(target("1", from: "pin") == "first")
        #expect(target("2", from: "pin") == "second")
        #expect(target("3", from: "pin") == nil)
        #expect(target("↑", from: "first") == "pin")
        #expect(target("↓", from: "pin") == "first")
        #expect(target("↓", from: "second") == "done")
        #expect(ConversationSidebarNavigation.Key(input: "0", up: "↑", down: "↓") == nil)
        #expect(ConversationSidebarNavigation.Key.digit(1).destination(from: nil, in: [.row(sidebarRow("only"))]) == address("only"))
    }

    @Test func neighborsFollowSidebarOrderAndStopAtTheEnds() {
        let rows = [sidebarRow("a"), sidebarRow("b"), sidebarRow("c")]
        #expect(ConversationSidebarNavigation.neighbor(.next, of: address("a"), in: rows) == address("b"))
        #expect(ConversationSidebarNavigation.neighbor(.previous, of: address("b"), in: rows) == address("a"))
        #expect(ConversationSidebarNavigation.neighbor(.previous, of: address("a"), in: rows) == nil)
        #expect(ConversationSidebarNavigation.neighbor(.next, of: address("c"), in: rows) == nil)
    }

    @Test func aConversationOutsideTheListStartsFromTheTopOrTheBottom() {
        let rows = [sidebarRow("a"), sidebarRow("b"), sidebarRow("c")]
        let sameThreadOnAnotherHost = ConversationAddress(hostID: book, threadID: "b")
        #expect(ConversationSidebarNavigation.neighbor(.next, of: nil, in: rows) == address("a"))
        #expect(ConversationSidebarNavigation.neighbor(.previous, of: nil, in: rows) == address("c"))
        #expect(ConversationSidebarNavigation.neighbor(.next, of: sameThreadOnAnotherHost, in: rows) == address("a"))
    }

    @Test func attentionPrefersTheNextPendingQuestionAndWrapsAround() {
        let rows = [
            sidebarRow("a", isUnread: true), sidebarRow("b"), sidebarRow("c", questionCount: 1, needsInput: true),
            sidebarRow("d", isUnread: true), sidebarRow("e", questionCount: 2, needsInput: true),
        ]
        #expect(ConversationSidebarNavigation.nextNeedingAttention(after: address("b"), in: rows) == address("c"))
        #expect(ConversationSidebarNavigation.nextNeedingAttention(after: address("c"), in: rows) == address("e"))
        #expect(ConversationSidebarNavigation.nextNeedingAttention(after: address("e"), in: rows) == address("c"))
        #expect(ConversationSidebarNavigation.nextNeedingAttention(after: nil, in: rows) == address("c"))
    }

    @Test func attentionSkipsCoveredQuestionsAndFindsWaitingTurnsWithoutQuestions() {
        let rows = [
            sidebarRow("covered", questionCount: 1), sidebarRow("done", isUnread: true),
            sidebarRow("waiting", activity: .waiting, needsInput: true),
        ]
        #expect(ConversationSidebarNavigation.nextNeedingAttention(after: nil, in: rows) == address("waiting"))
        #expect(ConversationSidebarNavigation.nextNeedingAttention(after: address("waiting"), in: rows) == address("done"))
    }

    @Test func attentionFallsBackToUnreadCompletions() {
        let rows = [sidebarRow("a", isUnread: true), sidebarRow("b"), sidebarRow("c", questionCount: 0), sidebarRow("d", isUnread: true)]
        #expect(ConversationSidebarNavigation.nextNeedingAttention(after: address("d"), in: rows) == address("a"))
        #expect(ConversationSidebarNavigation.nextNeedingAttention(after: address("a"), in: rows) == address("d"))
    }

    @Test func theCurrentConversationAloneNeedsNoNavigation() {
        let rows = [sidebarRow("a"), sidebarRow("b", isUnread: true, questionCount: 1, needsInput: true), sidebarRow("c")]
        #expect(ConversationSidebarNavigation.nextNeedingAttention(after: address("b"), in: rows) == nil)
    }

    private func address(_ threadID: String) -> ConversationAddress {
        sidebarRow(threadID).address
    }
}
