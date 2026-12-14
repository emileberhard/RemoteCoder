import Foundation
import Observation
import os

struct ConversationSearchHost: Sendable {
    enum Answer<Response: Sendable>: Sendable {
        case results(Response)
        case unsupported
    }

    typealias Search<Response: Sendable> = @Sendable (ConversationSearchParams) async throws -> Answer<Response>

    enum Availability: Sendable {
        case connected(keyword: Search<ConversationSearchResponse>, meaning: Search<ConversationMeaningResponse>?)
        case unreachable
    }

    let id: UUID
    let name: String
    let gatewayID: UUID?
    var ownerID: UUID? = nil
    let headers: [ConversationHeader]
    let marks: ConversationMarks
    let availability: Availability
    var connectionID: UUID? = nil

    var route: Route {
        switch availability {
        case let .connected(_, meaning):
            Route(id: id, gatewayID: gatewayID, ownerID: ownerID, connected: true,
                  byMeaning: meaning != nil, connectionID: connectionID)
        case .unreachable:
            Route(id: id, gatewayID: gatewayID, ownerID: ownerID, connected: false,
                  byMeaning: false, connectionID: nil)
        }
    }

    struct Route: Equatable, Sendable {
        let id: UUID
        let gatewayID: UUID?
        let ownerID: UUID?
        let connected: Bool
        let byMeaning: Bool
        let connectionID: UUID?

        init(id: UUID, gatewayID: UUID?, ownerID: UUID?, connected: Bool, byMeaning: Bool, connectionID: UUID?) {
            self.id = id
            self.gatewayID = gatewayID
            self.ownerID = ownerID
            self.connected = connected && (ownerID == nil || ownerID == gatewayID)
            self.byMeaning = self.connected && byMeaning
            self.connectionID = self.connected ? connectionID : nil
        }
    }

}

@MainActor
@Observable
final class ConversationSearchSession {
    nonisolated static let debounce = Duration.milliseconds(200)
    nonisolated static let meaningDebounce = Duration.milliseconds(600)
    nonisolated static let resultLimit = 50

    var query: String {
        didSet { if query != oldValue { queryChanged() } }
    }
    private(set) var focusRequest = 0
    private(set) var isActive = false
    private(set) var results = ConversationSearchResults()

    @ObservationIgnored private let hosts: @MainActor () -> [ConversationSearchHost]
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private var generation: UInt64 = 0
    private enum Activity: Equatable {
        case active
        case suspended
        case interrupted(preserveExpansion: Bool)
    }
    private enum QueryOutcome: String { case cancelled, superseded, firstResults }

    @ObservationIgnored private var activity = Activity.active
    @ObservationIgnored private var lastRunRoutes: [ConversationSearchHost.Route]?
    @ObservationIgnored private var search: Task<Void, Never>?
    @ObservationIgnored private let logger = AppLogger(category: "ConversationSearch")
    @ObservationIgnored private let signposter = OSSignposter(subsystem: "RemoteCoder", category: .pointsOfInterest)
    @ObservationIgnored private var queryInterval: OSSignpostIntervalState?

    init(clock: any Clock<Duration> = ContinuousClock(), hosts: @escaping @MainActor () -> [ConversationSearchHost]) {
        self.query = ""
        self.clock = clock
        self.hosts = hosts
    }

    #if DEBUG
    init(previewQuery: String, results: ConversationSearchResults) {
        self.query = previewQuery
        self.clock = ContinuousClock()
        self.hosts = { [] }
        self.isActive = true
        self.results = results
    }
    #endif

    func requestFocus() { focusRequest &+= 1 }

    func reveal(_ kind: ConversationSearchSection.Kind) {
        switch kind {
        case .titles: results.titles.isRevealed = true
        case .messages: results.messages.isRevealed = true
        case .meaning: results.meaning.isRevealed = true
        }
    }

    func recordOpening(_ row: ConversationSearchRow) {
        guard let index = results.section(row.section).rows.firstIndex(of: row) else { return }
        logger.notice("search result opened section=\(row.section.rawValue) rank=\(index + 1)")
    }

    func routingChanged() {
        guard activity == .active, isActive, let lastRunRoutes, lastRunRoutes != hosts().map(\.route) else { return }
        queryChanged(preserveExpansion: true)
    }

    func cancel() {
        cancelRun()
        if results.status.isSearching { results.status.isSearching = false }
    }

    func suspend() {
        guard activity == .active else { return }
        activity = results.status.isSearching ? .interrupted(preserveExpansion: true) : .suspended
        cancelRun()
    }

    func resume() {
        guard activity != .active else { return }
        let previous = activity
        activity = .active
        if case let .interrupted(preserveExpansion) = previous {
            queryChanged(preserveExpansion: preserveExpansion)
        }
    }

    private func cancelRun() {
        endQueryInterval(.cancelled)
        generation &+= 1
        search?.cancel()
        search = nil
    }

    private func queryChanged(preserveExpansion: Bool = false) {
        endQueryInterval(.superseded)
        cancelRun()
        queryInterval = signposter.beginInterval("ConversationSearchQuery", id: signposter.makeSignpostID())
        guard activity == .active else {
            activity = .interrupted(preserveExpansion: preserveExpansion)
            endQueryInterval(.cancelled)
            return
        }
        lastRunRoutes = nil
        let typed = query
        guard typed.prefix(4 * ConversationSearchQuery.maximumBytes).contains(where: { !$0.isWhitespace }) else {
            search = nil
            isActive = false
            results = ConversationSearchResults()
            endQueryInterval(.cancelled)
            return
        }
        if !isActive { isActive = true }
        if !preserveExpansion {
            results = ConversationSearchResults(status: .init(isSearching: true))
        } else {
            results.status = ConversationSearchStatus(isSearching: true)
        }
        let generation = generation
        let clock = clock
        search = Task { [weak self] in
            do { try await clock.sleep(for: Self.debounce) }
            catch { return }
            guard let self, self.isCurrent(generation) else { return }
            let hosts = self.hosts()
            self.lastRunRoutes = hosts.map(\.route)
            await Self.collect(typed, hosts: hosts, generation: generation, clock: clock) { [weak self] update in
                guard let self, self.isCurrent(generation) else { return false }
                self.publish(update)
                return true
            }
            if self.isCurrent(generation) { self.search = nil }
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        activity == .active && generation == self.generation && !Task.isCancelled
    }

    private func publish(_ update: ConversationSearchResults?) {
        guard var update else {
            isActive = false
            results = ConversationSearchResults()
            endQueryInterval(.cancelled)
            return
        }
        update.titles.isRevealed = results.titles.isRevealed
        update.messages.isRevealed = results.messages.isRevealed
        update.meaning.isRevealed = results.meaning.isRevealed
        if update != results {
            results = update
            signposter.emitEvent("ConversationSearchPublication")
        }
        if !update.isEmpty || !update.status.isSearching { endQueryInterval(.firstResults) }
    }

    private func endQueryInterval(_ outcome: QueryOutcome) {
        guard let interval = queryInterval else { return }
        signposter.endInterval("ConversationSearchQuery", interval, "outcome=\(outcome.rawValue, privacy: .public)")
        queryInterval = nil
    }

    private enum Reply<Value: Sendable>: Sendable {
        case results(Value)
        case unsupported
        case failed
    }

    private struct Keyword: Sendable {
        let rows: [ConversationSearchRow]
        let truncated: Bool
        let mirrorSync: [ConversationSearchResponse.MirrorSync]
    }

    private enum Update: Sendable {
        case keyword(Int, Reply<Keyword>)
        case meaning(Int, Reply<[ConversationSearchRow]>)
    }

    private struct Catalog {
        let host: ConversationSearchHost
        var keyword: Reply<Keyword>?
        var meaning: Reply<[ConversationSearchRow]>?
    }

    @concurrent
    private static func collect(
        _ typed: String, hosts: [ConversationSearchHost], generation: UInt64,
        clock: any Clock<Duration>, publish: @MainActor @Sendable (ConversationSearchResults?) -> Bool
    ) async {
        guard let query = ConversationSearchQuery(typed) else {
            _ = await publish(nil)
            return
        }
        let now = Date.now
        let titles = ConversationSearchMerge.titleMatches(on: hosts, query: query, generation: generation, now: now)
        let keywordParams = ConversationSearchParams(query: query.text, limit: resultLimit)
        let meaningParams = ConversationSearchParams(query: query.meaningText, limit: 20)
        let owners = Set(hosts.compactMap(\.ownerID))
        let destinations = hosts.filter { host in
            if let gatewayID = host.gatewayID, owners.contains(gatewayID) {
                guard ConversationSearchMerge.origin(gatewayID, among: hosts)?.id == host.id else { return false }
                return true
            }
            return host.ownerID == nil
        }
        let ownerUnavailable = owners.contains { id in
            guard let owner = ConversationSearchMerge.origin(id, among: hosts),
                  case .connected = owner.availability else { return true }
            return false
        }

        await withTaskGroup(of: Update.self) { group in
            var catalogs: [Catalog] = []
            for host in destinations {
                let index = catalogs.count
                guard case let .connected(keyword, meaning) = host.availability else {
                    catalogs.append(Catalog(host: host, keyword: .failed, meaning: .unsupported))
                    continue
                }
                catalogs.append(Catalog(host: host, meaning: meaning == nil ? .unsupported : nil))
                group.addTask {
                    await .keyword(index, request { try await keyword(keywordParams) } prepare: {
                        Keyword(rows: ConversationSearchMerge.keywordRows(from: $0, hosts: hosts, query: query,
                            generation: generation, now: now), truncated: $0.truncated, mirrorSync: $0.mirrorSync ?? [])
                    })
                }
                if let meaning {
                    group.addTask {
                        await .meaning(index, request {
                            try await clock.sleep(for: meaningDebounce - debounce)
                            try Task.checkCancellation()
                            return try await meaning(meaningParams)
                        } prepare: {
                            ConversationSearchMerge.meaningRows(from: $0, hosts: hosts, generation: generation, now: now)
                        })
                    }
                }
            }

            func snapshot() -> ConversationSearchResults {
                let keywordsSettled = catalogs.allSatisfy { $0.keyword != nil }
                let keywordReplies = catalogs.compactMap { catalog -> Keyword? in
                    guard case let .results(result) = catalog.keyword else { return nil }
                    return result
                }
                var status = ConversationSearchStatus(
                    isSearching: !keywordsSettled || catalogs.contains { $0.meaning == nil },
                    ownerUnavailable: ownerUnavailable
                )
                let mirrors = keywordReplies.flatMap(\.mirrorSync)
                let mirroredOrigins = Set(mirrors.map(\.hostId))
                for catalog in catalogs {
                    let host = catalog.host
                    switch catalog.keyword {
                    case .unsupported:
                        status.unsupportedHosts.append(host.name)
                    case .failed:
                        if let id = host.gatewayID, owners.contains(id) {
                            status.ownerUnavailable = true
                        } else if keywordsSettled, !(host.gatewayID.map(mirroredOrigins.contains) ?? false) {
                            status.unansweredHosts.append(host.name)
                        }
                    case let .results(result) where result.truncated:
                        status.partialHosts.append(host.name)
                    default: break
                    }
                    if case .failed = catalog.meaning { status.failedMeaningHosts.append(host.name) }
                }
                for mirror in mirrors where mirror.state != .synced {
                    let name = ConversationSearchMerge.origin(mirror.hostId, among: hosts)?.name ?? mirror.hostId.uuidString
                    switch mirror.state {
                    case .unknown:
                        if !status.unknownMirrorHosts.contains(name) { status.unknownMirrorHosts.append(name) }
                    case .pending, .failed:
                        if !status.partialHosts.contains(name) { status.partialHosts.append(name) }
                    case .synced: break
                    }
                }
                let meaningRows = catalogs.prefix { $0.meaning != nil }.flatMap { catalog -> [ConversationSearchRow] in
                    guard case let .results(rows) = catalog.meaning else { return [] }
                    return rows
                }
                return ConversationSearchMerge.results(localTitles: titles,
                    keyword: keywordsSettled ? keywordReplies.flatMap(\.rows) : [],
                    meaning: keywordsSettled ? meaningRows : [], status: status)
            }

            guard !Task.isCancelled, await publish(snapshot()) else { group.cancelAll(); return }
            for await update in group {
                switch update {
                case let .keyword(index, reply): catalogs[index].keyword = reply
                case let .meaning(index, reply): catalogs[index].meaning = reply
                }
                guard !Task.isCancelled, await publish(snapshot()) else { group.cancelAll(); return }
            }
        }
    }

    private nonisolated static func request<Response: Sendable, Value: Sendable>(
        _ search: () async throws -> ConversationSearchHost.Answer<Response>,
        prepare: (Response) -> Value
    ) async -> Reply<Value> {
        do {
            try Task.checkCancellation()
            switch try await search() {
            case let .results(response): return .results(prepare(response))
            case .unsupported: return .unsupported
            }
        } catch {
            return .failed
        }
    }
}
