import Foundation

struct ConversationSearchRow: Identifiable, Sendable {
    enum Headline: Sendable {
        case title(String)
        case excerpt(AttributedString)
        case untitled
    }

    let address: ConversationAddress
    let originGatewayID: UUID?
    let agentThreadID: String?
    let section: ConversationSearchSection.Kind
    let itemKey: String?
    let findTerm: String?
    let sessionKey: String?
    let generation: UInt64
    let headline: Headline
    let excerpt: AttributedString?
    let dateLabel: String?
    let provider: AgentProvider
    let folder: String?
    let hostName: String?
    let additionalHitCount: Int

    var id: String { "\(section.rawValue)|\(address.id)" }
    var additionalHitLabel: String? {
        guard additionalHitCount > 0 else { return nil }
        return additionalHitCount > 9 ? "9+ more" : "+\(additionalHitCount) more"
    }
    var openingAddress: ConversationAddress {
        ConversationAddress(hostID: address.hostID, threadID: agentThreadID ?? address.threadID)
    }
}

extension ConversationSearchRow: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.generation == rhs.generation }
}

struct ConversationSearchSection: Equatable, Sendable {
    enum Kind: String, Sendable {
        case titles
        case messages
        case meaning

        var visibleRowLimit: Int {
            switch self {
            case .titles: 4
            case .messages, .meaning: 10
            }
        }

        var retainedRowLimit: Int {
            switch self {
            case .titles: 50
            case .messages, .meaning: 100
            }
        }
    }

    let kind: Kind
    private(set) var rows: [ConversationSearchRow] = []
    var isRevealed = false

    var visibleRows: ArraySlice<ConversationSearchRow> { isRevealed ? rows[...] : rows.prefix(kind.visibleRowLimit) }
    var hiddenRowCount: Int { rows.count - visibleRows.count }

    mutating func append(_ row: ConversationSearchRow) {
        guard rows.count < kind.retainedRowLimit else { return }
        rows.append(row)
    }
}

struct ConversationSearchStatus: Equatable, Sendable {
    var isSearching = false
    var unansweredHosts: [String] = []
    var unsupportedHosts: [String] = []
    var partialHosts: [String] = []
    var failedMeaningHosts: [String] = []
    var unknownMirrorHosts: [String] = []
    var ownerUnavailable = false

    var isComplete: Bool {
        !isSearching && !ownerUnavailable && unansweredHosts.isEmpty && unsupportedHosts.isEmpty
            && partialHosts.isEmpty && failedMeaningHosts.isEmpty && unknownMirrorHosts.isEmpty
    }

    var summary: String? {
        var parts: [String] = []
        if isSearching { parts.append("Searching…") }
        if !partialHosts.isEmpty { parts.append("Search incomplete on \(partialHosts.formatted(.list(type: .and)))") }
        if !unknownMirrorHosts.isEmpty { parts.append("Search coverage unknown on \(unknownMirrorHosts.formatted(.list(type: .and)))") }
        if ownerUnavailable { parts.append("Message search unavailable") }
        if !failedMeaningHosts.isEmpty { parts.append("By meaning failed on \(failedMeaningHosts.formatted(.list(type: .and)))") }
        if !unansweredHosts.isEmpty { parts.append("No answer from \(unansweredHosts.formatted(.list(type: .and)))") }
        if !unsupportedHosts.isEmpty { parts.append("\(unsupportedHosts.formatted(.list(type: .and))) can't search messages yet") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

struct ConversationSearchResults: Equatable, Sendable {
    var titles = ConversationSearchSection(kind: .titles)
    var messages = ConversationSearchSection(kind: .messages)
    var meaning = ConversationSearchSection(kind: .meaning)
    var status = ConversationSearchStatus()

    var isEmpty: Bool { titles.rows.isEmpty && messages.rows.isEmpty && meaning.rows.isEmpty }

    func section(_ kind: ConversationSearchSection.Kind) -> ConversationSearchSection {
        switch kind {
        case .titles: titles
        case .messages: messages
        case .meaning: meaning
        }
    }
}

enum ConversationSearchMerge {
    static func titleMatches(on hosts: [ConversationSearchHost], query: ConversationSearchQuery,
                             generation: UInt64, now: Date) -> [ConversationSearchRow] {
        let showsHostLabels = ConversationSidebarProjection.showsHostLabels(targetCount: hosts.count)
        var matches: [(row: ConversationSearchRow, recency: Int64)] = []
        for host in hosts {
            for header in host.headers where !header.isDelegatedAgent && host.marks.purpose(of: header.id) != .probe {
                let title = ConversationSidebarProjection.title(for: header, pinnedName: host.marks.pinName(for: header.id))
                guard query.titleContainsEveryTerm(title) else { continue }
                let recency = Date(timeIntervalSince1970: TimeInterval(header.latestActivityAt))
                matches.append((
                    row: ConversationSearchRow(
                        address: ConversationAddress(hostID: host.id, threadID: header.id), originGatewayID: nil, agentThreadID: nil,
                        section: .titles, itemKey: nil, findTerm: nil, sessionKey: nil,
                        generation: generation, headline: .title(title), excerpt: nil,
                        dateLabel: dateLabel(recency, now: now), provider: AgentProvider.provider(forThreadID: header.id),
                        folder: folder(of: header.cwd), hostName: showsHostLabels ? host.name : nil, additionalHitCount: 0),
                    recency: header.latestActivityAt))
            }
        }
        return matches.sorted { $0.recency > $1.recency }
            .prefix(ConversationSearchSection.Kind.titles.retainedRowLimit).map(\.row)
    }

    static func keywordRows(from response: ConversationSearchResponse, hosts: [ConversationSearchHost],
                            query: ConversationSearchQuery, generation: UInt64, now: Date) -> [ConversationSearchRow] {
        let showsHostLabels = ConversationSidebarProjection.showsHostLabels(targetCount: hosts.count)
        var localTitles: [UUID: [String: String]] = [:]
        return response.conversations.compactMap { conversation in
            guard let host = origin(conversation.hostId, among: hosts),
                  host.marks.purpose(of: conversation.threadId) != .probe else { return nil }
            let excerpt = conversation.hit.map { query.emphasizedExcerpt($0.excerpt) }
            let knownTitle = conversation.title ?? {
                if localTitles[host.id] == nil {
                    localTitles[host.id] = Dictionary(host.headers.map { header in
                        (header.id, ConversationSidebarProjection.title(for: header, pinnedName: host.marks.pinName(for: header.id)))
                    }) { first, _ in first }
                }
                return localTitles[host.id]?[conversation.threadId]
            }()
            let headline: ConversationSearchRow.Headline = if let knownTitle { .title(knownTitle) }
                else if let excerpt { .excerpt(excerpt) } else { .untitled }
            let shownHits = excerpt == nil ? 0 : 1
            return ConversationSearchRow(
                address: ConversationAddress(hostID: host.id, threadID: conversation.threadId),
                originGatewayID: conversation.hostId, agentThreadID: conversation.titleMatch ? nil : conversation.hit?.agentThreadId,
                section: conversation.titleMatch ? .titles : .messages,
                itemKey: conversation.titleMatch ? nil : conversation.hit?.itemKey,
                findTerm: conversation.hit.flatMap { query.bestTerm(in: $0.excerpt) },
                sessionKey: conversation.sessionKey, generation: generation, headline: headline,
                excerpt: knownTitle == nil ? nil : excerpt,
                dateLabel: conversation.lastAt.map { dateLabel($0, now: now) }, provider: conversation.provider,
                folder: conversation.cwd.flatMap(folder(of:)), hostName: showsHostLabels ? host.name : nil,
                additionalHitCount: max(0, conversation.hitCount - shownHits))
        }
    }

    static func meaningRows(from response: ConversationMeaningResponse, hosts: [ConversationSearchHost],
                            generation: UInt64, now: Date) -> [ConversationSearchRow] {
        let showsHostLabels = ConversationSidebarProjection.showsHostLabels(targetCount: hosts.count)
        return response.conversations.compactMap { conversation in
            guard let host = origin(conversation.hostId, among: hosts),
                  host.marks.purpose(of: conversation.threadId) != .probe else { return nil }
            return ConversationSearchRow(
                address: ConversationAddress(hostID: host.id, threadID: conversation.threadId),
                originGatewayID: conversation.hostId, agentThreadID: nil, section: .meaning,
                itemKey: nil, findTerm: nil, sessionKey: conversation.sessionKey, generation: generation,
                headline: conversation.title.map(ConversationSearchRow.Headline.title) ?? .untitled,
                excerpt: AttributedString(conversation.excerpt),
                dateLabel: conversation.lastAt.map { dateLabel($0, now: now) }, provider: conversation.provider,
                folder: conversation.cwd.flatMap(folder(of:)), hostName: showsHostLabels ? host.name : nil,
                additionalHitCount: 0)
        }
    }

    static func origin(_ id: UUID, among hosts: [ConversationSearchHost]) -> ConversationSearchHost? {
        let matches = hosts.filter { $0.gatewayID == id }
        return matches.count == 1 ? matches.first : nil
    }

    static func results(localTitles: [ConversationSearchRow], keyword: [ConversationSearchRow],
                        meaning: [ConversationSearchRow], status: ConversationSearchStatus) -> ConversationSearchResults {
        var results = ConversationSearchResults(status: status)
        results.titles = section(.titles, rows: localTitles + keyword.filter { $0.section == .titles })
        let titles = results.titles.rows.prefix(ConversationSearchSection.Kind.titles.visibleRowLimit)
        results.messages = section(.messages, rows: keyword.filter { $0.section == .messages }, excluding: Array(titles))
        let messages = results.messages.rows.prefix(ConversationSearchSection.Kind.messages.visibleRowLimit)
        results.meaning = section(.meaning, rows: meaning, excluding: Array(titles) + messages)
        return results
    }

    private static func section(_ kind: ConversationSearchSection.Kind, rows: [ConversationSearchRow],
                                excluding earlierRows: [ConversationSearchRow] = []) -> ConversationSearchSection {
        var section = ConversationSearchSection(kind: kind)
        var addresses = Set(earlierRows.map(\.address))
        var sessionKeys = Set(earlierRows.compactMap(\.sessionKey))
        for row in rows {
            guard section.rows.count < kind.retainedRowLimit else { break }
            guard !addresses.contains(row.address), !(row.sessionKey.map(sessionKeys.contains) ?? false) else { continue }
            addresses.insert(row.address)
            if let key = row.sessionKey { sessionKeys.insert(key) }
            section.append(row)
        }
        return section
    }

    private static func dateLabel(_ date: Date, now: Date) -> String {
        ConversationSidebarDate.label(for: date, now: now, calendar: .current, locale: .current)
    }

    private static func folder(of path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }
}
