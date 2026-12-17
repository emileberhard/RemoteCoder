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
}

struct ConversationProviderChoices: Decodable, Equatable, Sendable {
    private var routes: [String: String?]
    private var options: [AgentProvider: [RouteOption]]
    private var routesAreComplete: Bool
    private(set) var geminiRoute: String?
    let error: String?

    private enum CodingKeys: String, CodingKey {
        case routes, error
        case routeOptions = "route_options"
        case geminiRoute = "gemini_route"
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
        geminiRoute = try values.decodeIfPresent(String.self, forKey: .geminiRoute)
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
        guard thread.switching?.switched != true else { return false }
        if case .select? = selection(for: thread.id) { return true }
        return ThreadModelProvider(thread.modelProvider, provider: thread.agentProvider)?.externalID == nil
            && !options(for: thread.id).isEmpty
    }

    func options(for threadID: String) -> [RouteOption] {
        options(for: AgentProvider.provider(forThreadID: threadID))
    }

    func options(for provider: AgentProvider) -> [RouteOption] { options[provider, default: []] }

    func routeName(for thread: ConversationHeader) -> String? {
        if let switching = thread.switching, switching.switched {
            return switching.selection.route.map { route in
                options(for: switching.selection.provider).first { $0.id == route }?.name ?? route
            }
        }
        guard case .select(let route)? = selection(for: thread.id) else { return nil }
        return options(for: thread.id).first { $0.id == route }?.name ?? route
    }

    var editableBudgets: [RouteOption] {
        var seen = Set<String>()
        return AgentProvider.allCases.flatMap { options(for: $0) }
            .filter { $0.budget?.editable == true && seen.insert($0.id).inserted }
    }

    mutating func recordRoute(_ route: String?, for threadID: String) { routes[threadID] = .some(route) }

    mutating func recordGeminiRoute(_ route: String) { geminiRoute = route }
}
