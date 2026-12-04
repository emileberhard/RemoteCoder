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

    init(legacyID id: String) {
        self.id = id
        name = switch id {
        case "subscription": "Automatic"
        case "chatgpt": "ChatGPT"
        case "copilot": "Copilot"
        case "openrouter": "OpenRouter"
        case "anthropic": "Anthropic"
        default: id.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }
}

struct ConversationProviderChoices: Decodable, Equatable, Sendable {
    private(set) var routes: [String: String]
    private let options: [AgentProvider: [RouteOption]]
    let error: String?

    private enum CodingKeys: String, CodingKey {
        case routes, claude, codex, error
        case routeOptions = "route_options"
    }

    private struct Failure: Decodable {
        let message: String?
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        error = (try? values.decode(Failure.self, forKey: .error))?.message
            ?? (try? values.decode(String.self, forKey: .error))
        routes = try values.decode([String: String?].self, forKey: .routes).compactMapValues { $0 }
        let dynamic = try values.decodeIfPresent([String: [RouteOption]].self, forKey: .routeOptions)
        options = [
            .claude: try dynamic?["claude"] ?? (values.decodeIfPresent([String].self, forKey: .claude) ?? []).map(RouteOption.init(legacyID:)),
            .codex: try dynamic?["codex"] ?? (values.decodeIfPresent([String].self, forKey: .codex) ?? []).map(RouteOption.init(legacyID:)),
            .antigravity: dynamic?["gemini"] ?? []
        ]
    }

    func offersChoice(for thread: ConversationHeader) -> Bool {
        if routes[thread.id] != nil { return true }
        return ThreadModelProvider(thread.modelProvider, threadID: thread.id)?.externalID == nil
            && !options(for: thread.id).isEmpty
    }

    func options(for threadID: String) -> [RouteOption] {
        options(for: AgentProvider.provider(forThreadID: threadID))
    }

    func options(for provider: AgentProvider) -> [RouteOption] { options[provider, default: []] }

    func routeName(for threadID: String) -> String? {
        guard let route = routes[threadID] else { return nil }
        return options(for: threadID).first { $0.id == route }?.name ?? route
    }

    var editableBudgets: [RouteOption] {
        var seen = Set<String>()
        return AgentProvider.allCases.flatMap { options(for: $0) }
            .filter { $0.budget?.editable == true && seen.insert($0.id).inserted }
    }

    mutating func recordRoute(_ route: String?, for threadID: String) { routes[threadID] = route }
}
