import Foundation

struct RouteBudget: Decodable, Equatable, Sendable {
    let limitUsd: Double
    let usedUsd: Double?
    let resetsAt: String
    let editable: Bool

    private enum CodingKeys: String, CodingKey {
        case limitUsd = "limit_usd"
        case usedUsd = "used_usd"
        case resetsAt = "resets_at"
        case editable
    }
}

struct RouteOption: Decodable, Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    var budget: RouteBudget?
    var quota: [AccountUsageWindow]?
    var credits: AntigravityCredits?

    private enum CodingKeys: String, CodingKey {
        case id, name, budget, quota, credits
    }

    private struct Credits: Decodable {
        let remainingCredits: Double
        let observedAt: Double

        private enum CodingKeys: String, CodingKey {
            case remainingCredits = "remaining_credits"
            case observedAt = "observed_at"
        }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        budget = try values.decodeIfPresent(RouteBudget.self, forKey: .budget)
        quota = try values.decodeIfPresent([AccountUsageWindow].self, forKey: .quota)
        credits = try values.decodeIfPresent(Credits.self, forKey: .credits).map {
            AntigravityCredits(remainingCredits: $0.remainingCredits, observedAt: $0.observedAt)
        }
    }
}

struct ConversationProviderChoices: Decodable, Equatable, Sendable {
    private var routes: [String: String?]
    private var options: [AgentProvider: [RouteOption]]
    private var routesAreComplete: Bool
    let error: String?

    private enum CodingKeys: String, CodingKey {
        case routes, error
        case routeOptions = "route_options"
    }

    private struct Failure: Decodable {
        let message: String?
        let code: String?
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let failure = try? values.decode(Failure.self, forKey: .error) {
            error = failure.message ?? failure.code ?? "Some inference routes are unavailable."
        } else {
            error = try values.decodeIfPresent(String.self, forKey: .error)
        }
        routes = try values.decode([String: String?].self, forKey: .routes)
        routesAreComplete = error == nil
        let wireOptions = try values.decode([String: [RouteOption]].self, forKey: .routeOptions)
        options = [
            .claude: wireOptions["claude"] ?? [],
            .codex: wireOptions["codex"] ?? [],
            .antigravity: wireOptions["gemini"] ?? []
        ]
    }

    func preservingRouterChoices(from previous: Self?) -> Self {
        guard error != nil, let previous else { return self }
        var snapshot = self
        snapshot.routes = previous.routes
        snapshot.routesAreComplete = previous.routesAreComplete
        snapshot.options[.claude] = previous.options[.claude]
        snapshot.options[.codex] = previous.options[.codex]
        return snapshot
    }

    func selection(for threadID: String) -> ConversationSettingsUpdate.RouteChange? {
        if let route = routes[threadID] { return .init(route) }
        return routesAreComplete ? .useDefault : nil
    }

    func offersChoice(for thread: ConversationHeader) -> Bool {
        if case .select? = selection(for: thread.id) { return true }
        return ThreadModelProvider(thread.modelProvider, threadID: thread.id)?.externalID == nil
            && !options(for: thread.id).isEmpty
    }

    func options(for threadID: String) -> [RouteOption] {
        options(for: AgentProvider.provider(forThreadID: threadID))
    }

    func options(for provider: AgentProvider) -> [RouteOption] { options[provider, default: []] }

    func routeName(for threadID: String) -> String? {
        guard case .select(let route)? = selection(for: threadID) else { return nil }
        return options(for: threadID).first { $0.id == route }?.name ?? route
    }

    var editableBudgets: [RouteOption] {
        var seen = Set<String>()
        return AgentProvider.allCases.flatMap { options(for: $0) }
            .filter { $0.budget?.editable == true && seen.insert($0.id).inserted }
    }

    mutating func recordRoute(_ route: String?, for threadID: String) { routes[threadID] = .some(route) }
}
