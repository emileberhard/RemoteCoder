import Foundation

struct ConversationSidebarRequest: Sendable {
    let hosts: [ConversationSidebarHostInput]
    let selectedHostID: UUID?
    let arrangement: ConversationDrawerArrangement
    let drafts: [UnsentDraftRow]
    let hiddenDraftCount: Int
    let now: Date

    func snapshot(arrangedBy layout: ConversationDrawerLayout, condensedPaths: CondensedPathCache,
                  dateLabels: ConversationSidebarDateCache) -> ConversationSidebarSnapshot {
        ConversationSidebarSnapshot(
            drafts: drafts, hiddenDraftCount: hiddenDraftCount,
            items: ConversationSidebarProjection.items(hosts: hosts, selectedHostID: selectedHostID, layout: layout, arrangement: arrangement,
                                                       condensedPaths: condensedPaths, now: now, dateLabels: dateLabels),
            hostStates: ConversationSidebarProjection.hostStates(hosts: hosts)
        )
    }
}

actor ConversationSidebarPreparer {
    private let condensedPaths = CondensedPathCache()
    private let dateLabels = ConversationSidebarDateCache()

    func snapshot(of request: ConversationSidebarRequest) -> ConversationSidebarSnapshot {
        request.snapshot(arrangedBy: .live(at: request.now), condensedPaths: condensedPaths, dateLabels: dateLabels)
    }
}
