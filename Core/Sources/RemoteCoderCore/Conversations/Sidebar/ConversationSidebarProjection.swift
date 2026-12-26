import Foundation

/// One sidebar row, already resolved against its owning host's home path,
/// pins and activity state.
struct ConversationSidebarRow: Identifiable, Equatable, Sendable {
    let id: String
    let address: ConversationAddress
    let hostName: String
    /// False while only one host is configured.
    let showsHostLabel: Bool
    var availabilityLabel: String? = nil
    let title: String
    let preview: String
    let sidebarDate: Date
    let dateLabel: String
    let ageLabel: String
    let workingDirectory: String
    let isPinned: Bool
    let isUnread: Bool
    let isSelected: Bool
    let isLoading: Bool
    let activity: CodexGatewayDaemon.ActivityState?
    var canRename = false
    var canRegenerateName = true
    var canFork = true
    var isAutomation = false
    var forkSource: ConversationAddress? = nil
    var questionCount: Int? = nil
    var settlement: Settlement = .unavailable
    var isProbablyDone = false
    var needsInput = false
    var notifications: Notifications = .unavailable
    var inferenceProvider: String? = nil
    var canChooseInferenceProvider = false
    var switchedProvider: AgentProvider? = nil

    var provider: AgentProvider { switchedProvider ?? AgentProvider.provider(forThreadID: address.threadID) }

    enum Settlement: Equatable, Sendable {
        case unavailable
        case unsettled
        case settled
    }

    enum Notifications: Equatable, Sendable {
        case unavailable
        case enabled
        case muted
    }

    var isSettled: Bool { settlement == .settled }
    var isMuted: Bool { notifications == .muted }
    var canSettle: Bool { settlement == .unsettled && activity != .working }
}

enum ConversationSectionFold: Equatable, Sendable {
    case expanded
    case folded
}

struct ConversationSectionSummary: Equatable, Sendable {
    var fold: ConversationSectionFold
    let rowCount: Int
    let unreadCount: Int
    let liveActivity: CodexGatewayDaemon.ActivityState?
}

struct ConversationProjectHeader: Equatable, Sendable {
    let key: String
    let title: String
    let hostName: String?
    var summary: ConversationSectionSummary
}

enum ConversationSidebarItem: Identifiable, Equatable, Sendable {
    enum ID: Hashable, Sendable {
        case pinnedHeader
        case chatsHeader
        case project(String)
        case more(String)
        case automationsHeader
        case moreAutomations
        case settledHeader
        case moreSettled
        case row(String)
    }

    case pinnedHeader(ConversationSectionSummary)
    case chatsHeader
    case project(ConversationProjectHeader)
    case more(projectKey: String, hiddenCount: Int)
    case automationsHeader(ConversationSectionSummary)
    case moreAutomations(hiddenCount: Int)
    case settledHeader(ConversationSectionSummary)
    case moreSettled(hiddenCount: Int)
    case row(ConversationSidebarRow)

    static func risingRowIDs(from old: [Self], to new: [Self]) -> Set<String> {
        let oldIDs = old.compactMap { item in if case let .row(row) = item { row.id } else { nil } }
        let newIDs = new.compactMap { item in if case let .row(row) = item { row.id } else { nil } }
        let shared = Set(oldIDs).intersection(newIDs)
        let oldPositions = Dictionary(uniqueKeysWithValues: oldIDs.filter { shared.contains($0) }.enumerated().map { ($0.element, $0.offset) })
        return Set(newIDs.filter { shared.contains($0) }.enumerated().compactMap { index, id in
            guard let previous = oldPositions[id], index < previous else { return nil }
            return id
        })
    }

    func keepingFold(of displayed: Self) -> Self {
        switch (self, displayed) {
        case (.pinnedHeader(var summary), .pinnedHeader(let shown)):
            summary.fold = shown.fold
            return .pinnedHeader(summary)
        case (.project(var header), .project(let shown)):
            header.summary.fold = shown.summary.fold
            return .project(header)
        case (.automationsHeader(var summary), .automationsHeader(let shown)):
            summary.fold = shown.fold
            return .automationsHeader(summary)
        case (.settledHeader(var summary), .settledHeader(let shown)):
            summary.fold = shown.fold
            return .settledHeader(summary)
        default:
            return self
        }
    }

    var id: ID {
        switch self {
        case .pinnedHeader: .pinnedHeader
        case .chatsHeader: .chatsHeader
        case let .project(header): .project(header.key)
        case let .more(key, _): .more(key)
        case .automationsHeader: .automationsHeader
        case .moreAutomations: .moreAutomations
        case .settledHeader: .settledHeader
        case .moreSettled: .moreSettled
        case let .row(row): .row(row.id)
        }
    }
}

struct UnloadedPinnedConversation: Identifiable, Equatable, Sendable {
    let id: String
    let title: String?
}

/// A host's own loading and drawer status, so a failing host is attributable
/// instead of silently missing from the merged list.
struct ConversationSidebarHostState: Identifiable, Equatable, Sendable {
    let hostID: UUID
    let hostName: String
    let isLoading: Bool
    let status: HostPresentation.DrawerStatus?
    let rowCount: Int
    var canLoadMore = false
    var hasDiscardedHeaders = false
    var unloadedPins: [UnloadedPinnedConversation] = []
    var showsHostLabel = false

    var id: String { ExecutionTarget(hostID: hostID).id }
}

struct ConversationSidebarSnapshot: Equatable, Sendable {
    let drafts: [UnsentDraftRow]
    let hiddenDraftCount: Int
    let items: [ConversationSidebarItem]
    let hostStates: [ConversationSidebarHostState]

    func heldInLayout(of displayed: Self) -> Self {
        let updated = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        return Self(drafts: drafts, hiddenDraftCount: hiddenDraftCount, items: displayed.items.map { shown in updated[shown.id]?.keepingFold(of: shown) ?? shown },
                    hostStates: hostStates)
    }
}

/// Everything the projection needs from one retained chat model.
struct ConversationSidebarHostInput {
    let hostID: UUID
    let hostName: String
    let threads: [ConversationHeader]
    let marks: ConversationMarks
    let remoteHomePath: String?
    let activity: @Sendable (String) -> CodexGatewayDaemon.ActivityState?
    let activeThreadID: String?
    let loadingThreadID: String?
    let isLoading: Bool
    var presentation: HostPresentation? = nil
    var questionAskTimesByThreadID: [String: [Int64]] = [:]
    let waitingSince: @Sendable (String) -> Int64?
    var projects: [String: ProjectIdentity] = [:]
    var settlementEdits: [String: Int] = [:]
    var canLoadMore = false
    var hasDiscardedHeaders = false
    var unloadedPins: [UnloadedPinnedConversation] = []
    var providers: ConversationProviderChoices? = nil
    var antigravityFeatures: Set<AntigravityFeature> = []

    var target: ExecutionTarget { ExecutionTarget(hostID: hostID) }
}

enum ConversationSidebarProjection {
    static func showsHostLabels(targetCount: Int) -> Bool { targetCount > 1 }

    static func layout(hosts: [ConversationSidebarHostInput], at date: Date) -> ConversationDrawerLayout {
        let capturedAt = Int64(date.timeIntervalSince1970)
        var ranksByTarget: [ExecutionTarget: [String: ConversationDrawerRank]] = [:]
        for host in hosts {
            var ranks: [String: ConversationDrawerRank] = [:]
            ranks.reserveCapacity(host.threads.count)
            for thread in host.threads where !thread.isDelegatedAgent {
                ranks[thread.id] = drawerRank(of: thread, on: host, at: capturedAt)
            }
            ranksByTarget[host.target] = ranks
        }
        return ConversationDrawerLayout(capturedAt: capturedAt, ranksByTarget: ranksByTarget)
    }

    static func unreadLayout(hosts: [ConversationSidebarHostInput], previous: ConversationDrawerLayout?,
                             at date: Date) -> ConversationDrawerLayout {
        let capturedAt = previous?.capturedAt ?? Int64(date.timeIntervalSince1970)
        var unread: [ExecutionTarget: [String: ConversationDrawerRank]] = [:]
        for host in hosts {
            let retained = previous?.ranks(on: host.target) ?? [:]
            for thread in host.threads where !thread.isDelegatedAgent {
                if let rank = retained[thread.id],
                   rank.holdsSettlement(edit: host.settlementEdits[thread.id] ?? 0, mark: .init(of: thread.id, in: host.marks)) {
                    unread[host.target, default: [:]][thread.id] = rank
                } else if host.marks.isUnread(thread) {
                    unread[host.target, default: [:]][thread.id] = drawerRank(of: thread, on: host, at: capturedAt)
                }
            }
        }
        return ConversationDrawerLayout(capturedAt: capturedAt, ranksByTarget: unread)
    }

    static func admittingLayout(hosts: [ConversationSidebarHostInput], layout: ConversationDrawerLayout) -> ConversationDrawerLayout {
        var arrivals: [ExecutionTarget: [String: ConversationDrawerRank]] = [:]
        for host in hosts {
            let captured = layout.ranks(on: host.target)
            for thread in host.threads where !thread.isDelegatedAgent {
                let edit = host.settlementEdits[thread.id] ?? 0
                guard captured[thread.id]?.holdsSettlement(edit: edit, mark: .init(of: thread.id, in: host.marks)) != true
                else { continue }
                arrivals[host.target, default: [:]][thread.id] = drawerRank(of: thread, on: host, at: layout.capturedAt)
            }
        }
        return arrivals.isEmpty ? layout : layout.admitting(arrivals)
    }

    static func settlement(of thread: ConversationHeader, marks: ConversationMarks,
                           activity: CodexGatewayDaemon.ActivityState?, questionAskTimes: [Int64],
                           waitingSince: Int64?, settlementEdit: Int, captured: ConversationDrawerRank?,
                           at now: Int64) -> ConversationSidebarRow.Settlement {
        guard marks.offersSettlement, !thread.isDelegatedAgent else { return .unavailable }
        let live = ConversationDrawerRank(thread, activity: activity, questionAskTimes: questionAskTimes,
                                          waitingSince: waitingSince, marks: marks, settlementEdit: settlementEdit, at: now)
        return !marks.isPinned(thread.id) && held(live, captured).isSettled ? .settled : .unsettled
    }

    private static func drawerRank(of thread: ConversationHeader, on host: ConversationSidebarHostInput,
                                   at now: Int64) -> ConversationDrawerRank {
        drawerRank(of: thread, activity: host.activity(thread.id), on: host, at: now)
    }

    private static func drawerRank(of thread: ConversationHeader, activity: CodexGatewayDaemon.ActivityState?,
                                   on host: ConversationSidebarHostInput, at now: Int64) -> ConversationDrawerRank {
        ConversationDrawerRank(thread, activity: activity,
                               questionAskTimes: host.questionAskTimesByThreadID[thread.id] ?? [],
                               waitingSince: activity == .waiting ? host.waitingSince(thread.id) : nil, marks: host.marks,
                               settlementEdit: host.settlementEdits[thread.id] ?? 0, at: now)
    }

    private static func held(_ live: ConversationDrawerRank, _ captured: ConversationDrawerRank?) -> ConversationDrawerRank {
        guard let captured, captured.holdsSettlement(edit: live.settlementEdit, mark: live.settlementMark) else { return live }
        return captured
    }

    /// Pinned rows by name, then automation rows, then rows that need you,
    /// running rows, unread rows and the rest, each tier by latest activity,
    /// then settled rows by latest activity, with the composite address as a
    /// stable tie-breaker. Projects mode groups the unpinned, unsettled rows by
    /// project and orders the projects by their latest activity. A row captured in `layout` keeps its
    /// rank, settlement included, while the drawer stays open until its
    /// settlement mark changes on any device, except that Unread Only lists a
    /// row that turns unread among the chats; a row the capture did not know
    /// keeps its first admitted rank.
    static func items(
        hosts: [ConversationSidebarHostInput],
        selectedHostID: UUID?,
        layout: ConversationDrawerLayout,
        arrangement: ConversationDrawerArrangement,
        condensedPaths: CondensedPathCache,
        now: Date = .now,
        dateLabels: ConversationSidebarDateCache = ConversationSidebarDateCache()
    ) -> [ConversationSidebarItem] {
        let rankDate = arrangement.ranking == .live ? Int64(now.timeIntervalSince1970) : layout.capturedAt
        let rows = RowBuilder(hosts: hosts, showsHostLabel: showsHostLabels(targetCount: hosts.count), condensedPaths: condensedPaths,
                              now: now, dateLabel: dateLabels.labeler(now: now, calendar: .current, locale: .current))
        var slots: [Slot] = []
        slots.reserveCapacity(hosts.reduce(0) { $0 + $1.threads.count })
        for (hostIndex, host) in hosts.enumerated() {
            let captured = layout.ranks(on: host.target)
            for (threadIndex, thread) in host.threads.enumerated() where !thread.isDelegatedAgent {
                // Only the visible host's open conversation is "current";
                // a hidden host's selection is its own business.
                let isSelected = host.hostID == selectedHostID
                    && host.activeThreadID == thread.id
                let activity = host.activity(thread.id)
                let live = drawerRank(of: thread, activity: activity, on: host, at: rankDate)
                let previous = held(live, captured[thread.id])
                let rank = arrangement.ranking == .live ? live : previous
                let purpose = host.marks.purpose(of: thread.id)
                if purpose == .probe, !live.isLive, !isSelected { continue }
                let isPinned = host.marks.isPinned(thread.id)
                let isAutomation = purpose == .automation
                let retained = arrangement.unreadOnly && (live.isUnread || previous.isUnread)
                let isSettled = !isPinned && rank.isSettled && !retained
                if arrangement.unreadOnly, !isSelected, !retained { continue }
                slots.append(Slot(
                    host: hostIndex,
                    thread: threadIndex,
                    address: ConversationAddress(hostID: host.hostID, threadID: thread.id),
                    pinnedTitle: isPinned ? title(for: thread, pinnedName: host.marks.pinName(for: thread.id)) : nil,
                    live: live,
                    rank: rank,
                    activity: activity,
                    isSelected: isSelected,
                    isAutomation: isAutomation,
                    isSettled: isSettled,
                    project: arrangement.mode == .projects && !isPinned && !isSettled && !isAutomation
                        ? project(of: thread, on: host, condensedPaths: condensedPaths) : nil
                ))
            }
        }
        slots.sort { $0.precedes($1) }

        var items: [ConversationSidebarItem] = []
        items.reserveCapacity(slots.count + 8)
        let pinned = slots.prefix(while: \.isPinned)
        if !pinned.isEmpty {
            let fold = fold(isFolded: arrangement.isPinnedFolded)
            items.append(.pinnedHeader(summary(of: pinned, fold: fold)))
            if fold != .folded { items.append(contentsOf: pinned.map(rows.item)) }
        }
        let unpinned = slots.dropFirst(pinned.count)
        let automations = unpinned.prefix(while: \.isAutomation)
        appendAutomations(automations, to: &items, arrangement: arrangement, rows: rows)
        let remaining = unpinned.dropFirst(automations.count)
        let chats = remaining.prefix { !$0.isSettled }
        if arrangement.mode == .projects {
            appendProjects(of: chats, to: &items, arrangement: arrangement, rows: rows)
        } else {
            if !items.isEmpty, !chats.isEmpty { items.append(.chatsHeader) }
            items.append(contentsOf: chats.map(rows.item))
        }
        appendSettled(remaining.dropFirst(chats.count), to: &items, arrangement: arrangement, rows: rows)
        return items
    }

    private static func appendAutomations(_ automations: ArraySlice<Slot>, to items: inout [ConversationSidebarItem],
                                          arrangement: ConversationDrawerArrangement, rows: RowBuilder) {
        guard !automations.isEmpty else { return }
        let fold = fold(isFolded: arrangement.isAutomationsFolded)
        items.append(.automationsHeader(summary(of: automations, fold: fold)))
        let shown: [Slot] = switch fold {
        case .folded: []
        case .expanded: limited(automations, to: arrangement.automationRowLimit)
        }
        items.append(contentsOf: shown.map(rows.item))
        if fold == .expanded, automations.count > shown.count {
            items.append(.moreAutomations(hiddenCount: automations.count - shown.count))
        }
    }

    private static func appendProjects(of chats: ArraySlice<Slot>, to items: inout [ConversationSidebarItem],
                                       arrangement: ConversationDrawerArrangement, rows: RowBuilder) {
        var groups: [String: [Slot]] = [:]
        var projects: [String: Project] = [:]
        for slot in chats {
            guard let project = slot.project else { continue }
            groups[project.key, default: []].append(slot)
            projects[project.key] = project
        }
        let ordered: [(key: String, latest: Int64, slots: [Slot])] = groups
            .map { key, slots in (key: key, latest: slots.map(\.rank.recency).max() ?? .min, slots: slots) }
            .sorted { lhs, rhs in lhs.latest != rhs.latest ? lhs.latest > rhs.latest : lhs.key < rhs.key }
        for group in ordered {
            guard let project = projects[group.key] else { continue }
            let fold = fold(isFolded: arrangement.foldedProjects.contains(group.key))
            items.append(.project(ConversationProjectHeader(
                key: group.key,
                title: project.title,
                hostName: rows.showsHostLabel ? project.hostName : nil,
                summary: summary(of: group.slots, fold: fold)
            )))
            guard fold != .folded else { continue }
            let limit = arrangement.revealedProjects.contains(group.key)
                ? group.slots.count : arrangement.projectRowLimit ?? group.slots.count
            items.append(contentsOf: group.slots.prefix(limit).map(rows.item))
            if group.slots.count > limit {
                items.append(.more(projectKey: group.key, hiddenCount: group.slots.count - limit))
            }
        }
    }

    private static func appendSettled(_ settled: ArraySlice<Slot>, to items: inout [ConversationSidebarItem],
                                      arrangement: ConversationDrawerArrangement, rows: RowBuilder) {
        guard !settled.isEmpty else { return }
        let fold = fold(isFolded: arrangement.isSettledFolded)
        items.append(.settledHeader(summary(of: settled, fold: fold)))
        let limit: Int? = switch fold {
        case .folded: 0
        case .expanded: arrangement.settledRowLimit
        }
        let shown = limited(settled, to: limit)
        items.append(contentsOf: shown.map(rows.item))
        if fold == .expanded, settled.count > shown.count {
            items.append(.moreSettled(hiddenCount: settled.count - shown.count))
        }
    }

    private static func limited(_ slots: ArraySlice<Slot>, to limit: Int?) -> [Slot] {
        guard let limit else { return Array(slots) }
        return slots.enumerated().filter { $0.offset < limit || $0.element.isSelected }.map(\.element)
    }

    private static func summary(of slots: some Collection<Slot>, fold: ConversationSectionFold) -> ConversationSectionSummary {
        let liveActivity: CodexGatewayDaemon.ActivityState? = if slots.contains(where: \.needsInput) {
            .waiting
        } else if slots.contains(where: { $0.activity == .working }) {
            .working
        } else if slots.contains(where: { $0.activity == .unknown }) {
            .unknown
        } else {
            nil
        }
        return ConversationSectionSummary(fold: fold, rowCount: slots.count, unreadCount: slots.count(where: \.live.isUnread),
                                          liveActivity: liveActivity)
    }

    private static func fold(isFolded: Bool) -> ConversationSectionFold {
        isFolded ? .folded : .expanded
    }

    private struct Project {
        let key: String
        let title: String
        let hostName: String?
    }

    private static func project(of thread: ConversationHeader, on host: ConversationSidebarHostInput,
                                condensedPaths: CondensedPathCache) -> Project {
        let hostScope = host.hostID.uuidString
        guard let identity = host.projects[thread.cwd] else {
            return Project(key: "\(hostScope)|directory|\(thread.cwd)",
                           title: condensedPaths.condensedPath(thread.cwd, remoteHomePath: host.remoteHomePath),
                           hostName: host.hostName)
        }
        return switch identity.kind {
        case .remote:
            Project(key: "remote|\(identity.key)", title: identity.name, hostName: nil)
        case .repository:
            Project(key: "\(hostScope)|repository|\(identity.key)", title: identity.name, hostName: host.hostName)
        case .directory:
            Project(key: "\(hostScope)|directory|\(identity.key)",
                    title: condensedPaths.condensedPath(identity.root, remoteHomePath: host.remoteHomePath),
                    hostName: host.hostName)
        }
    }

    private struct Slot {
        let host: Int
        let thread: Int
        let address: ConversationAddress
        let pinnedTitle: String?
        let live: ConversationDrawerRank
        let rank: ConversationDrawerRank
        let activity: CodexGatewayDaemon.ActivityState?
        let isSelected: Bool
        let isAutomation: Bool
        let isSettled: Bool
        let project: Project?

        var isPinned: Bool { pinnedTitle != nil }
        var needsInput: Bool { live.tier == .needsYou }
        private var sectionOrder: Int { isAutomation ? 0 : isSettled ? 2 : 1 }

        func precedes(_ other: Slot) -> Bool {
            switch (pinnedTitle, other.pinnedTitle) {
            case (let title?, let otherTitle?):
                let order = title.localizedStandardCompare(otherTitle)
                if order != .orderedSame { return order == .orderedAscending }
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil):
                if sectionOrder != other.sectionOrder { return sectionOrder < other.sectionOrder }
                if sectionOrder != 2, rank.tier != other.rank.tier { return rank.tier.rawValue < other.rank.tier.rawValue }
                if rank.recency != other.rank.recency { return rank.recency > other.rank.recency }
            }
            return address.id < other.address.id
        }
    }

    private struct RowBuilder {
        let hosts: [ConversationSidebarHostInput]
        let showsHostLabel: Bool
        let condensedPaths: CondensedPathCache
        let now: Date
        let dateLabel: (Date) -> String

        func item(_ slot: Slot) -> ConversationSidebarItem {
            let host = hosts[slot.host]
            let thread = host.threads[slot.thread]
            let gemini = thread.agentProvider == .antigravity
            let nameActions = host.marks.nameActions(for: thread.id,
                regenerates: !gemini || host.antigravityFeatures.contains(.titleRegeneration))
            let sidebarDate = Date(timeIntervalSince1970: TimeInterval(thread.latestActivityAt))
            return .row(ConversationSidebarRow(
                id: slot.address.id,
                address: slot.address,
                hostName: host.hostName,
                showsHostLabel: showsHostLabel,
                availabilityLabel: host.presentation?.rowLabel,
                title: slot.pinnedTitle ?? title(for: thread, pinnedName: host.marks.pinName(for: thread.id)),
                preview: thread.preview,
                sidebarDate: sidebarDate,
                dateLabel: dateLabel(sidebarDate),
                ageLabel: ConversationSidebarDate.age(of: sidebarDate, now: now),
                workingDirectory: condensedPaths.condensedPath(thread.cwd, remoteHomePath: host.remoteHomePath),
                isPinned: slot.isPinned,
                isUnread: slot.live.isUnread,
                isSelected: slot.isSelected,
                isLoading: host.loadingThreadID == thread.id,
                activity: slot.activity,
                canRename: nameActions.canRename,
                canRegenerateName: nameActions.canRegenerateName,
                canFork: !gemini || host.antigravityFeatures.contains(.fork),
                isAutomation: slot.isAutomation,
                forkSource: thread.forkedFromThreadID.map { ConversationAddress(hostID: host.hostID, threadID: $0) },
                questionCount: host.questionAskTimesByThreadID[thread.id]?.count,
                settlement: !host.marks.offersSettlement ? .unavailable : slot.isSettled ? .settled : .unsettled,
                isProbablyDone: !slot.live.isLive && !slot.isSettled && host.marks.isProbablyDone(thread),
                needsInput: slot.needsInput,
                notifications: !host.marks.offersMute ? .unavailable : host.marks.isMuted(thread.id) ? .muted : .enabled,
                inferenceProvider: host.providers?.routeName(for: thread),
                canChooseInferenceProvider: host.providers?.offersChoice(for: thread) == true,
                switchedProvider: thread.switching?.switched == true ? thread.agentProvider : nil
            ))
        }
    }

    static func hostStates(hosts: [ConversationSidebarHostInput]) -> [ConversationSidebarHostState] {
        hosts.map { host in
            ConversationSidebarHostState(
                hostID: host.hostID,
                hostName: host.hostName,
                isLoading: host.isLoading,
                status: host.presentation?.drawerStatus,
                rowCount: host.threads.filter { !$0.isDelegatedAgent }.count,
                canLoadMore: host.canLoadMore,
                hasDiscardedHeaders: host.hasDiscardedHeaders,
                unloadedPins: host.unloadedPins,
                showsHostLabel: showsHostLabels(targetCount: hosts.count)
            )
        }
    }

    static func title(for header: ConversationHeader, pinnedName: String?) -> String {
        if let pinnedName { return pinnedName }
        return header.displayTitle
    }
}
