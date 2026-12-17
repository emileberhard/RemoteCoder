import Foundation

enum RouterAccountRead: String, Sendable {
    case cached, claude, codex, all
}

actor AccountAPIClient {
    private let host: GatewayHostConfiguration
    private let routes: @MainActor @Sendable () -> GatewayRoutes?

    init(host: GatewayHostConfiguration, routes: @escaping @MainActor @Sendable () -> GatewayRoutes?) {
        self.host = host
        self.routes = routes
    }

    func claudeAccounts() async throws -> ClaudeRouterAccountList {
        try await claudeRequest(path: "claude/accounts", method: "GET", body: nil)
    }

    func readRouterAccounts(_ read: RouterAccountRead) async throws -> ClaudeRouterAccountList {
        if read == .cached { return try await claudeAccounts() }
        let body = try JSONEncoder().encode(read == .claude ? [:] : ["scope": read.rawValue])
        return try await claudeRequest(path: "claude/accounts/refresh", method: "POST", body: body)
    }

    func setClaudePreference(_ preference: ClaudeAccountPreference) async throws -> ClaudeRouterAccountList {
        try await claudeRequest(path: "claude/accounts/preference", method: "PUT", body: JSONEncoder().encode(preference))
    }

    func setCodexRoute(_ route: String) async throws -> ClaudeRouterAccountList {
        struct Input: Encodable { let route: String }
        return try await claudeRequest(path: "codex/route", method: "PUT", body: JSONEncoder().encode(Input(route: route)))
    }

    func setGeminiRoute(_ route: String) async throws {
        let body = try JSONEncoder().encode(["route": route])
        let (data, status) = try await requestData(path: "antigravity/route", method: "PUT", body: body, query: [])
        guard (200..<300).contains(status) else { throw rejection(status: status, data: data) }
    }

    func conversationProviders() async throws -> ConversationProviderChoices {
        try await request(path: "conversation/provider", method: "GET",
            acceptPartial: { $0.options(for: .antigravity).contains { $0.id == "subscription" } })
    }

    func setConversationProvider(_ route: String?, threadID: String) async throws -> ConversationProviderChoices {
        let body = try JSONEncoder().encode(["threadId": threadID, "route": route])
        return try await request(path: "conversation/provider", method: "PUT", body: body)
    }

    func setMonthlyBudget(_ limit: Double, route: String) async throws {
        let body = try JSONEncoder().encode(["limit_usd": limit])
        let (data, status) = try await requestData(path: "accounts/budgets/\(route)", method: "PUT", body: body, query: [])
        guard (200..<300).contains(status) else { throw rejection(status: status, data: data) }
    }

    func redeemCodexReset(account: ProviderAccountSnapshot, attempt: ResetRedemptionAttempt) async throws -> AccountResetRedemptionResult {
        struct Input: Encodable { let resetId: String; let idempotencyKey: String; let generation: UInt64 }
        return try await redemptionRequest(path: "accounts/\(account.id)/resets/redeem", accountName: attempt.accountName,
            body: JSONEncoder().encode(Input(resetId: attempt.resetId, idempotencyKey: attempt.canonicalIdempotencyKey, generation: account.generation)))
    }

    func redeemClaudeReset(accountID: String, attempt: ResetRedemptionAttempt) async throws -> AccountResetRedemptionResult {
        struct Input: Encodable { let accountId: String; let resetId: String; let idempotencyKey: String }
        return try await redemptionRequest(path: "claude/accounts/resets/redeem", accountName: attempt.accountName,
            body: JSONEncoder().encode(Input(accountId: accountID, resetId: attempt.resetId, idempotencyKey: attempt.canonicalIdempotencyKey)))
    }

    private func claudeRequest(path: String, method: String, body: Data?) async throws -> ClaudeRouterAccountList {
        let response: ClaudeRouterAccountList = try await request(path: path, method: method, body: body)
        try response.validate()
        return response
    }

    func refreshedDirectory(interactive: Bool) async throws -> AccountDirectoryResponse {
        if interactive {
            return try await directory(query: [URLQueryItem(name: "fresh", value: "true")])
        }
        return try await directory(query: [URLQueryItem(name: "refresh", value: "true"), URLQueryItem(name: "wait", value: "refresh")])
    }

    private func directory(query: [URLQueryItem]) async throws -> AccountDirectoryResponse {
        let response: AccountDirectoryResponse = try await request(path: "accounts", method: "GET", query: query)
        guard response.schemaVersion == 2, Set(response.accounts.map(\.id)).count == response.accounts.count else {
            throw AccountServiceError.invalidResponse
        }
        for account in response.accounts {
            guard account.windows.allSatisfy({ $0.usedPercent.isFinite && (0...100).contains($0.usedPercent) }) else {
                throw AccountServiceError.invalidResponse
            }
        }
        return response
    }

    private struct RouterFailure: Decodable {
        struct Detail: Decodable { let code: String; let message: String? }
        let error: Detail
    }

    private func request<T: Decodable & Sendable>(path: String, method: String, body: Data? = nil,
                                                 query: [URLQueryItem] = [], acceptPartial: ((T) -> Bool)? = nil) async throws -> T {
        let (data, status) = try await requestData(path: path, method: method, body: body, query: query)
        if (200..<300).contains(status) { return try JSONDecoder().decode(T.self, from: data) }
        if let acceptPartial, let partial = try? JSONDecoder().decode(T.self, from: data), acceptPartial(partial) {
            return partial
        }
        throw rejection(status: status, data: data)
    }

    private func requestData(path: String, method: String, body: Data?, query: [URLQueryItem]) async throws -> (Data, Int) {
        guard let routes = await routes() else { throw AccountServiceError.unavailable(host.displayName) }
        guard let base = host.gatewayHTTPBaseURL(),
              var components = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false) else {
            throw AccountServiceError.invalidResponse
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw AccountServiceError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: path == "claude/accounts/refresh" ? 45 : path.hasPrefix("claude/") || path.hasSuffix("/route") || path == "conversation/provider" ? 15 : 100)
        request.httpShouldHandleCookies = false
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer \(host.authToken)", forHTTPHeaderField: "Authorization")
        if path == "conversation/provider" {
            request.setValue(GatewayClient.providerOptIn, forHTTPHeaderField: "X-RemoteCoder-Agent-Providers")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, rawResponse) = try await routes.send(request, traffic: method == "GET" ? .exchange : .mutation) {
            try await $1.data(for: $0)
        }
        guard let response = rawResponse as? HTTPURLResponse, data.count <= 2 * 1_024 * 1_024 else {
            throw AccountServiceError.invalidResponse
        }
        return (data, response.statusCode)
    }

    private func rejection(status: Int, data: Data) -> AccountServiceError {
        if let failure = try? JSONDecoder().decode(RouterFailure.self, from: data) {
            return .rejected(failure.error.message ?? failure.error.code)
        }
        if let message = try? JSONDecoder().decode([String: String].self, from: data)["error"] {
            return .rejected(message)
        }
        if status == 404 || status == 503 { return .unavailable(host.displayName) }
        return .rejected("Account request failed (\(status)).")
    }

    private func redemptionRequest(path: String, accountName: String, body: Data) async throws -> AccountResetRedemptionResult {
        guard let routes = await routes(), let base = host.gatewayHTTPBaseURL() else {
            throw ResetRedemptionError.unavailable(AccountServiceError.unavailable(host.displayName).localizedDescription)
        }
        var request = URLRequest(url: base.appending(path: path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.httpShouldHandleCookies = false
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("Bearer \(host.authToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data: Data
        let rawResponse: URLResponse
        do {
            (data, rawResponse) = try await routes.send(request, traffic: .mutation) { try await $1.data(for: $0) }
        } catch {
            throw ResetRedemptionError(ResetSubmissionCertainty.transport(error), message: error.localizedDescription)
        }
        guard let response = rawResponse as? HTTPURLResponse else {
            throw ResetRedemptionError.unconfirmed(ResetRedemptionState.unconfirmedMessage)
        }
        guard (200..<300).contains(response.statusCode) else {
            let failure = data.count <= 2 * 1_024 * 1_024 ? try? JSONDecoder().decode(RouterFailure.self, from: data) : nil
            let code = failure?.error.code
            let message = ["reauthorization_required", "reset_credential_missing", "reset_credential_unavailable", "codex_credential_unavailable"]
                .contains(code ?? "") ? AccountResetMessages.unavailable(code: "reauthorization_required", accountName: accountName)
                : AccountResetMessages.refusal(code: code)
            throw ResetRedemptionError(ResetSubmissionCertainty.response(status: response.statusCode, code: code), message: message)
        }
        guard data.count <= 2 * 1_024 * 1_024 else {
            throw ResetRedemptionError.unconfirmed(ResetRedemptionState.unconfirmedMessage)
        }
        do { return try JSONDecoder().decode(AccountResetRedemptionResult.self, from: data) }
        catch { throw ResetRedemptionError.unconfirmed(ResetRedemptionState.unconfirmedMessage) }
    }
}
