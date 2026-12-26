import Foundation

struct ConversationSidebarRequest: Sendable {
    let hosts: [ConversationSidebarHostInput]
    let selectedHostID: UUID?
    let arrangement: ConversationDrawerArrangement
    let drafts: [UnsentDraftRow]
    let hiddenDraftCount: Int
    let now: Date

    func arrange(by layout: ConversationDrawerLayout, condensedPaths: CondensedPathCache, dateLabels: ConversationSidebarDateCache)
        -> (snapshot: ConversationSidebarSnapshot, admittedLayout: ConversationDrawerLayout) {
        let result = ConversationSidebarProjection(hosts: hosts, selectedHostID: selectedHostID, layout: layout,
            arrangement: arrangement, condensedPaths: condensedPaths, now: now, dateLabels: dateLabels)
        return (ConversationSidebarSnapshot(drafts: drafts, hiddenDraftCount: hiddenDraftCount, items: result.items,
                                            hostStates: result.hostStates), result.layout)
    }
}

actor ConversationSidebarPreparer {
    private let condensedPaths = CondensedPathCache()
    private let dateLabels = ConversationSidebarDateCache()

    func snapshot(of request: ConversationSidebarRequest) -> ConversationSidebarSnapshot {
        request.arrange(by: .live(at: request.now), condensedPaths: condensedPaths, dateLabels: dateLabels).snapshot
    }
}
