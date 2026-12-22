import Foundation
import Testing
@testable import RemoteCoderCore

struct ConversationSidebarSectionsTests {
    @Test func projectsKeepTheirSectionWhenFoldedAndIgnoreMoreItems() {
        let folded = project("remote|github.com/example/site", isFolded: true)
        let open = project("remote|github.com/example/remotecoder", isFolded: false)
        let sections = ConversationSidebarSections.sections(of: [
            .pinnedHeader(summary(isFolded: false)),
            .row(sidebarRow("pinned", isPinned: true)),
            .project(folded),
            .project(open),
            .row(sidebarRow("first")),
            .more(projectKey: open.key, hiddenCount: 3),
        ])

        #expect(sections.map(\.kind) == [.pinned(summary(isFolded: false)), .project(folded), .project(open)])
        #expect(sections.map { $0.rows.map(\.address.threadID) } == [["pinned"], [], ["first"]])
        #expect(Set(sections.map(\.id)).count == sections.count)
    }

    @Test func theSettledShelfClosesThePrecedingRowsAndCarriesItsHiddenCount() {
        let sections = ConversationSidebarSections.sections(of: [
            .row(sidebarRow("recent")),
            .settledHeader(summary(isFolded: false)),
            .row(sidebarRow("settled")),
            .moreSettled(hiddenCount: 4),
        ])

        #expect(sections.map(\.kind) == [.unsectioned, .settled(summary(isFolded: false), hiddenRowCount: 4)])
        #expect(sections.map { $0.rows.map(\.address.threadID) } == [["recent"], ["settled"]])

        let folded = ConversationSidebarSections.sections(of: [.row(sidebarRow("recent")), .settledHeader(summary(isFolded: true))])
        #expect(folded.map(\.kind) == [.unsectioned, .settled(summary(isFolded: true), hiddenRowCount: 0)])
        #expect(folded.last?.rows.isEmpty == true)
        #expect(Set(sections.map(\.id)).count == sections.count)
    }

    private func project(_ key: String, isFolded: Bool) -> ConversationProjectHeader {
        ConversationProjectHeader(key: key, title: key, hostName: nil, summary: summary(isFolded: isFolded))
    }

    private func summary(isFolded: Bool) -> ConversationSectionSummary {
        ConversationSectionSummary(fold: isFolded ? .folded : .expanded, rowCount: 1, unreadCount: 0, liveActivity: nil)
    }
}
