import Foundation
import Testing
@testable import RemoteCoderCore

struct QuickEntryRecentsTests {
    @Test func conversationsNeedingInputComeFirstThenTheMostRecent() {
        let items: [ConversationSidebarItem] = [
            .pinnedHeader(ConversationSectionSummary(fold: .expanded, rowCount: 1, unreadCount: 0, liveActivity: nil)),
            .row(sidebarRow("pinned-old", at: 10)),
            .more(projectKey: "remote|example", hiddenCount: 2),
            .row(sidebarRow("newest", at: 400)),
            .row(sidebarRow("question", at: 100, questionCount: 2, needsInput: true)),
            .row(sidebarRow("waiting", at: 50, activity: .waiting, needsInput: true)),
            .row(sidebarRow("working", at: 300, activity: .working)),
            .row(sidebarRow("answered", at: 200, questionCount: 0)),
        ]

        let recents = QuickEntryRecents.rows(from: items, limit: 10).map(\.address.threadID)

        #expect(recents == ["question", "waiting", "newest", "working", "answered", "pinned-old"])
    }

    @Test func theListStopsAtItsLimitAndBreaksTiesByIdentity() {
        let items: [ConversationSidebarItem] = [
            .row(sidebarRow("b", at: 100)), .row(sidebarRow("a", at: 100)), .row(sidebarRow("c", at: 90)),
        ]

        #expect(QuickEntryRecents.rows(from: items, limit: 2).map(\.address.threadID) == ["a", "b"])
    }

    @Test func automationRunsDoNotDisplaceRecentsUnlessExplicitlyPinned() {
        let items: [ConversationSidebarItem] = [
            .row(sidebarRow("automatic", at: 300, isAutomation: true)),
            .row(sidebarRow("pinned-automatic", at: 200, isPinned: true, isAutomation: true)),
            .row(sidebarRow("conversation", at: 100)),
        ]

        #expect(QuickEntryRecents.rows(from: items, limit: 2).map(\.address.threadID) == ["pinned-automatic", "conversation"])
    }
}
