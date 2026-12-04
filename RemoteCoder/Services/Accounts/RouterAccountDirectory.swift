import Foundation
import Observation

@Observable @MainActor
final class RouterAccountDirectory {
    private(set) var state = ClaudeRouterAccountState()
    private(set) var isRefreshing = false
    private(set) var isSelecting = false
    private(set) var error: String?
    private(set) var conversationProviders: [UUID: ConversationProviderChoices] = [:]
    let resetRedemptions: AccountResetRedemptions
    @ObservationIgnored private var hosts: [GatewayHostConfiguration] = []
    @ObservationIgnored private var clients: [UUID: AccountAPIClient] = [:]
    @ObservationIgnored private let routes: @MainActor @Sendable (GatewayHostConfiguration) -> GatewayRoutes?
    @ObservationIgnored private let isConnected: @MainActor @Sendable (UUID) -> Bool
    private var respondingHostID: UUID?
    @ObservationIgnored private var revision = UUID()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var operationID: UUID?
    @ObservationIgnored private var refreshProbesUsage = false
    @ObservationIgnored private var providerReadIDs: [UUID: UUID] = [:]
    @ObservationIgnored private var providerWrites: Set<UUID> = []

    init(storage: HostStorage,
         beginBackgroundExecution: @escaping AccountResetRedemptions.BeginBackgroundExecution,
         routes: @escaping @MainActor @Sendable (GatewayHostConfiguration) -> GatewayRoutes?,
         isConnected: @escaping @MainActor @Sendable (UUID) -> Bool) {
        self.routes = routes
        self.isConnected = isConnected
        resetRedemptions = AccountResetRedemptions(storage: storage, provider: .claude, beginBackgroundExecution: beginBackgroundExecution)
    }

    var accounts: [ClaudeRouterAccount] { state.accounts }
    var copilot: CopilotRouterAccount? { state.copilot }
    var effectiveAccount: ClaudeRouterAccount? {
        switch state.choice {
        case .route(let route)? where route != "anthropic": nil
        default: accounts.first { $0.id == (state.preference ?? state.automatic) }
        }
    }
    var canSelect: Bool { respondingHostID != nil && !isSelecting }

    @discardableResult
    func reconcile(_ configured: [GatewayHostConfiguration]) -> Bool {
        let connectionChanged = hosts.count != configured.count || configured.contains { host in
            !hosts.contains { $0.id == host.id && $0.hasSameConnection(as: host) }
        }
        guard connectionChanged else { hosts = configured; return false }
        stopReading()
        providerReadIDs.removeAll()
        conversationProviders = conversationProviders.filter { id, _ in
            configured.contains { next in next.id == id && hosts.contains { $0.id == id && $0.hasSameConnection(as: next) } }
        }
        for previous in hosts where !configured.contains(where: { $0.id == previous.id && $0.hasSameConnection(as: previous) }) {
            resetRedemptions.retire(hostID: previous.id)
        }
        resetRedemptions.retainHosts(Set(configured.map(\.id)))
        if let respondingHostID,
           !configured.contains(where: { host in
               host.id == respondingHostID && hosts.contains { $0.id == host.id && $0.hasSameConnection(as: host) }
           }) { self.respondingHostID = nil }
        clients = Dictionary(uniqueKeysWithValues: configured.map { host in
            let retained = hosts.contains { $0.id == host.id && $0.hasSameConnection(as: host) }
            return (host.id, retained ? clients[host.id] ?? client(for: host) : client(for: host))
        })
        hosts = configured
        if configured.isEmpty {
            state = ClaudeRouterAccountState()
            resetRedemptions.retainAccounts([])
            error = nil
        }
        return true
    }

    func refreshConversationProviders() async {
        await withTaskGroup(of: (UUID, UUID, ConversationProviderChoices?).self) { group in
            for (host, client) in clients where !providerWrites.contains(host) {
                let readID = UUID()
                providerReadIDs[host] = readID
                group.addTask { (host, readID, try? await client.conversationProviders()) }
            }
            for await (host, readID, options) in group {
                guard !Task.isCancelled else { return }
                guard providerReadIDs[host] == readID, let options else { continue }
                let snapshot = options.preservingRouterChoices(from: conversationProviders[host])
                if conversationProviders[host] != snapshot { conversationProviders[host] = snapshot }
            }
        }
    }

    func setConversationProvider(_ route: String?, for address: ConversationAddress, gateway: GatewayClient) async throws {
        guard let client = clients[address.hostID],
              let current = conversationProviders[address.hostID],
              route.map({ id in current.options(for: address.threadID).contains { $0.id == id } }) ?? true else {
            throw AccountServiceError.rejected("This provider is unavailable for the conversation.")
        }
        guard providerWrites.insert(address.hostID).inserted else {
            throw AccountServiceError.rejected("A provider selection is already in progress on this gateway.")
        }
        providerReadIDs.removeValue(forKey: address.hostID)
        defer { providerWrites.remove(address.hostID) }
        let change = ConversationSettingsUpdate.RouteChange(route)
        if let response = try await gateway.updateConversationRouteIfSupported(threadID: address.threadID, route: change) {
            guard clients[address.hostID] === client else { throw CancellationError() }
            guard response.route == change else { throw AccountServiceError.invalidResponse }
            conversationProviders[address.hostID]?.recordRoute(route, for: address.threadID)
        } else {
            guard clients[address.hostID] === client else { throw CancellationError() }
            let confirmed = try await client.setConversationProvider(route, threadID: address.threadID)
            guard clients[address.hostID] === client else { throw CancellationError() }
            conversationProviders[address.hostID] = confirmed
            guard confirmed.selection(for: address.threadID) == change else { throw AccountServiceError.invalidResponse }
        }
    }

    func setGeminiRoute(_ route: String, hostID: UUID) async throws {
        guard let client = clients[hostID],
              conversationProviders[hostID]?.options(for: .antigravity).contains(where: { $0.id == route }) == true else {
            throw AccountServiceError.rejected("This provider is unavailable on this gateway.")
        }
        guard providerWrites.insert(hostID).inserted else {
            throw AccountServiceError.rejected("A provider selection is already in progress on this gateway.")
        }
        providerReadIDs.removeValue(forKey: hostID)
        defer { providerWrites.remove(hostID) }
        try await client.setGeminiRoute(route)
        guard clients[hostID] === client else { throw CancellationError() }
        conversationProviders[hostID]?.recordGeminiRoute(route)
    }

    func setMonthlyBudget(_ limit: Double, route: String, hostID: UUID) async throws {
        guard limit.isFinite, limit > 0, let client = clients[hostID],
              conversationProviders[hostID]?.editableBudgets.contains(where: { $0.id == route }) == true else {
            throw AccountServiceError.rejected("This budget is unavailable.")
        }
        try await client.setMonthlyBudget(limit, route: route)
        guard clients[hostID] === client else { throw CancellationError() }
        await refreshConversationProviders()
        guard clients[hostID] === client else { throw CancellationError() }
        guard conversationProviders[hostID]?.editableBudgets.first(where: { $0.id == route })?.budget?.limitUsd == limit else {
            throw AccountServiceError.rejected("Saved the limit, but couldn't refresh the budget.")
        }
    }

    func routeName(_ route: String, provider: AgentProvider, hostID: UUID? = nil) -> String {
        (hostID ?? respondingHostID).flatMap {
            conversationProviders[$0]?.options(for: provider).first { $0.id == route }?.name
        } ?? route
    }

    private func unavailableMessage(for selection: RouterSelection, hostID: UUID? = nil) -> String {
        switch selection {
        case .claude(.route(let route)): "\(routeName(route, provider: .claude, hostID: hostID)) unavailable."
        case .codex(let route): "\(routeName(route, provider: .codex, hostID: hostID)) unavailable."
        case .claude: "Claude account unavailable."
        }
    }

    func requestRead() {
        guard !hosts.isEmpty, !isSelecting, task == nil else { return }
        _ = startRefresh(interactive: false)
    }

    func refresh(interactive: Bool) async {
        await resetRedemptions.restore()
        guard !hosts.isEmpty else { error = "No gateway is available for Claude accounts."; return }
        guard !isSelecting else { return }
        if let task {
            let fence = revision
            let needsProbe = interactive && !refreshProbesUsage
            await task.value
            guard needsProbe, !Task.isCancelled, revision == fence, !isSelecting else { return }
            await refresh(interactive: true)
            return
        }
        await startRefresh(interactive: interactive).value
    }

    private func startRefresh(interactive: Bool) -> Task<Void, Never> {
        let fence = revision
        let operationID = UUID()
        self.operationID = operationID
        refreshProbesUsage = interactive
        isRefreshing = true
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, revision == fence, self.operationID == operationID else { return }
            defer { finish(operationID: operationID, fence: fence) }
            var failures: Set<String> = []
            var succeeded = false
            var receivedRouteOptions = false
            let configured = hosts
            for offset in stride(from: 0, to: configured.count, by: 3) {
                let batch = configured[offset..<min(configured.count, offset + 3)]
                await withTaskGroup(of: (GatewayHostConfiguration, Result<ClaudeRouterAccountList, Error>).self) { group in
                    for host in batch {
                        guard let client = clients[host.id] else {
                            failures.insert("\(host.displayName): Gateway unavailable")
                            continue
                        }
                        group.addTask {
                            do {
                                let response = try await (interactive ? client.refreshClaudeAccounts() : client.claudeAccounts())
                                return (host, .success(response))
                            } catch { return (host, .failure(error)) }
                        }
                    }
                    for await (host, result) in group {
                        guard !Task.isCancelled, revision == fence else { group.cancelAll(); return }
                        do {
                            let inventory = try result.get()
                            guard !receivedRouteOptions || inventory.reportsRouteOptions else { continue }
                            try state.accept(inventory)
                            respondingHostID = host.id
                            succeeded = true
                            receivedRouteOptions = inventory.reportsRouteOptions
                        } catch is CancellationError { continue }
                        catch { failures.insert("\(host.displayName): \(error.localizedDescription)") }
                    }
                }
                guard !Task.isCancelled, revision == fence else { return }
            }
            if succeeded {
                error = nil
                resetRedemptions.retainAccounts(Set(accounts.map(\.id)))
            }
            else {
                respondingHostID = nil
                error = failures.isEmpty ? "No gateway is available for Claude accounts." : failures.sorted().joined(separator: "\n")
            }
        }
        self.task = task
        return task
    }

    func select(_ selection: RouterSelection) async {
        guard !isSelecting else { error = "An account selection is already in progress."; return }
        guard state.offers(selection) else {
            error = unavailableMessage(for: selection)
            return
        }
        guard !hosts.isEmpty else { error = "No gateway is available for account selection."; return }
        stopReading()
        let fence = revision
        let operationID = UUID()
        self.operationID = operationID
        isSelecting = true
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, revision == fence, self.operationID == operationID else { return }
            defer { finish(operationID: operationID, fence: fence) }
            let candidates = hosts.filter { $0.id == respondingHostID } + hosts.filter { $0.id != respondingHostID }
            var failures: Set<String> = []
            for host in candidates {
                guard !Task.isCancelled, revision == fence else { return }
                guard let client = clients[host.id] else {
                    failures.insert("\(host.displayName): Gateway unavailable")
                    continue
                }
                let available: ClaudeRouterAccountList
                do { available = try await client.claudeAccounts() }
                catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled, revision == fence else { return }
                    failures.insert("\(host.displayName): \(error.localizedDescription)")
                    continue
                }
                guard !Task.isCancelled, revision == fence else { return }
                guard available.offers(selection) else {
                    failures.insert("\(host.displayName): \(unavailableMessage(for: selection, hostID: host.id))")
                    continue
                }
                do { try state.accept(available) }
                catch { self.error = error.localizedDescription; return }
                respondingHostID = host.id
                do {
                    let response = try await submit(selection, client: client)
                    guard !Task.isCancelled, revision == fence else { return }
                    guard response.confirms(selection) else { throw AccountServiceError.invalidResponse }
                    try state.accept(response)
                    error = nil
                } catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled, revision == fence else { return }
                    let selectionError = error.localizedDescription
                    let readbackHosts = [host] + candidates.filter { $0.id != host.id }
                    for readbackHost in readbackHosts {
                        guard !Task.isCancelled, revision == fence else { return }
                        guard let readback = clients[readbackHost.id] else {
                            failures.insert("\(readbackHost.displayName): Gateway unavailable")
                            continue
                        }
                        do {
                            let confirmed = try await readback.claudeAccounts()
                            guard !Task.isCancelled, revision == fence else { return }
                            guard !available.reportsRouteOptions || confirmed.reportsRouteOptions else { continue }
                            try state.accept(confirmed)
                            respondingHostID = readbackHost.id
                            self.error = confirmed.confirms(selection) ? nil : selectionError
                            return
                        } catch is CancellationError { return }
                        catch { failures.insert("\(readbackHost.displayName): \(error.localizedDescription)") }
                    }
                    guard !Task.isCancelled, revision == fence else { return }
                    respondingHostID = nil
                    self.error = ([selectionError] + failures.sorted()).joined(separator: "\n")
                }
                return
            }
            respondingHostID = nil
            error = failures.isEmpty ? "No gateway is available for Claude accounts." : failures.sorted().joined(separator: "\n")
        }
        self.task = task
        await task.value
    }

    private func submit(_ selection: RouterSelection, client: AccountAPIClient) async throws -> ClaudeRouterAccountList {
        switch selection {
        case .claude(let choice):
            return try await client.setClaudePreference(ClaudeAccountPreference(choice))
        case .codex(let route):
            return try await client.setCodexRoute(route)
        }
    }

    private func finish(operationID: UUID, fence: UUID) {
        guard revision == fence, self.operationID == operationID else { return }
        task = nil
        self.operationID = nil
        isRefreshing = false
        isSelecting = false
    }

    func stopReading() {
        revision = UUID()
        task?.cancel()
        task = nil
        operationID = nil
        isRefreshing = false
        isSelecting = false
    }

    func redeemReset(accountID: String, offer: AccountResetOffer) async {
        guard let account = accounts.first(where: { $0.id == accountID }),
              account.resets?.isStale(now: .now) == false,
              account.resets?.offers?.contains(offer) == true, offer.canUse(now: .now),
              let hostID = respondingHostID else { return }
        await resetRedemptions.redeem(accountID: accountID, accountName: account.label, hostID: hostID, gatewayAccountID: account.id, offer: offer,
            operation: { [weak self] attempt in
                guard let self else { throw CancellationError() }
                guard let current = accounts.first(where: { $0.id == attempt.gatewayAccountID }),
                      current.resets?.isStale(now: .now) == false,
                      current.resets?.offers?.contains(offer) == true, offer.canUse(now: .now) else {
                    throw ResetRedemptionError.rejected("Reset offer changed. Refresh this account.")
                }
                return try await submitReset(attempt: attempt)
            }, refresh: { [weak self] in await self?.refreshAfterReset() })
    }

    func retryReset(accountID: String) async {
        await resetRedemptions.retry(accountID: accountID,
            operation: { [weak self] attempt in
                guard let self else { throw CancellationError() }
                return try await submitReset(attempt: attempt)
            }, refresh: { [weak self] in await self?.refreshAfterReset() })
    }

    private func submitReset(attempt: ResetRedemptionAttempt) async throws -> AccountResetRedemptionResult {
        let gateways = hosts.compactMap { host in clients[host.id].map { (host: host, client: $0) } }
        guard !gateways.isEmpty, accounts.contains(where: { $0.id == attempt.gatewayAccountID }) else {
            let message = "Claude account unavailable."
            let removed = !gateways.isEmpty && error == nil && !accounts.isEmpty
            throw removed ? ResetRedemptionError.rejected(message) : ResetRedemptionError.unavailable(message)
        }
        let ranked = ResetRedemptionFailover.ranked(gateways, preferred: attempt.hostID, id: \.host.id, isConnected: isConnected)
        return try await ResetRedemptionFailover.submit(through: ranked, name: { $0.host.displayName }) { gateway in
            try await gateway.client.redeemClaudeReset(accountID: attempt.gatewayAccountID, attempt: attempt)
        }
    }

    func refresh(interactive: Bool, resumingResetsWithin fence: UUID) async {
        await refresh(interactive: interactive)
        guard !Task.isCancelled else { return }
        resetRedemptions.resume(now: .now, fence: fence, operation: { [weak self] _, attempt in
            guard let self else { throw CancellationError() }
            return try await submitReset(attempt: attempt)
        }, refresh: { [weak self] in await self?.refreshAfterReset() })
    }

    private func refreshAfterReset() async {
        if !isSelecting { stopReading() }
        if let task { await task.value }
        await refresh(interactive: true)
    }

    private func client(for host: GatewayHostConfiguration) -> AccountAPIClient {
        AccountAPIClient(host: host) { [routes] in routes(host) }
    }
}

#if DEBUG
extension RouterAccountDirectory {
    func showPreview(_ list: ClaudeRouterAccountList) throws {
        try state.accept(list)
        respondingHostID = UUID()
    }
}
#endif
