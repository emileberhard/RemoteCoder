import Foundation
import Observation

@Observable @MainActor
final class AccountDirectory {
    struct HostAccounts: Identifiable {
        let host: GatewayHostConfiguration
        var accounts: [ProviderAccountSnapshot] = []
        var managedCodex = false
        var error: String?
        var isRefreshing = false
        var id: UUID { host.id }
    }
    struct HostAccount: Identifiable, Equatable {
        let host: GatewayHostConfiguration
        let account: ProviderAccountSnapshot
        var id: String { "\(host.id.uuidString)|\(account.id)" }
    }
    struct AccountGroup: Identifiable, Equatable {
        let id: String
        let provider: AgentProvider
        let title: String
        let hosts: [HostAccount]
        var sample: ProviderAccountSnapshot
    }

    struct CodexAccounts {
        let hosted: [AccountGroup]
        let additional: [ClaudeRouterAccount]
        let automaticID: String?

        var isEmpty: Bool { hosted.isEmpty && additional.isEmpty }

        func isAutomatic(_ group: AccountGroup) -> Bool {
            automaticID != nil && group.sample.identity?.workspace == automaticID
        }

        func selected(on hostID: UUID?) -> SubscriptionUsage? {
            if let group = hosted.first(where: { isAutomatic($0) }) {
                return subscription(group)
            }
            if let account = additional.first(where: { $0.id == automaticID }) {
                return subscription(account)
            }
            return hosted.first { $0.hosts.contains { $0.host.id == hostID } }.map { subscription($0) }
        }

        var comparison: [SubscriptionUsage] {
            hosted.map { subscription($0) } + additional.map { subscription($0) }
        }

        private func subscription(_ group: AccountGroup) -> SubscriptionUsage {
            SubscriptionUsage(group, automatic: isAutomatic(group))
        }

        private func subscription(_ account: ClaudeRouterAccount) -> SubscriptionUsage {
            SubscriptionUsage(account, marks: account.id == automaticID ? ["Automatic"] : [])
        }
    }

    var codexAccounts: CodexAccounts {
        let hosted = groups.filter { $0.provider == .codex }
        let workspaces = Set(hosted.compactMap { $0.sample.identity?.workspace })
        let list = router.state.list
        let additional = (list?.codexAccounts ?? []).filter { !workspaces.contains($0.id) }
        return CodexAccounts(hosted: hosted, additional: additional, automaticID: list?.codexAutomatic)
    }

    private(set) var hosts: [HostAccounts] = []
    private var hostGroups: [AccountGroup] = []
    var groups: [AccountGroup] {
        let managed = Set(hosts.filter(\.managedCodex).map(\.id))
        return hostGroups.map { group in
            guard group.provider == .codex, let id = group.sample.identity?.workspace,
                  group.hosts.contains(where: { managed.contains($0.host.id) }) else { return group }
            var result = group
            guard let account = router.state.list?.codexAccounts?.first(where: { $0.id == id }) else {
                result.sample.stale = true
                result.sample.error = router.error ?? router.state.list?.codexInventoryError
                    ?? (router.state.list == nil ? nil : "Usage unavailable")
                return result
            }
            result.sample.plan = account.plan
            result.sample.windows = account.windows
            result.sample.observedAt = account.observedAt
            result.sample.stale = router.error != nil || account.isUsageStale(observedAt: account.observedAt, now: .now)
            result.sample.error = router.error ?? account.usageError ?? (account.credential == .ready ? nil : account.notice)
            result.sample.resets = group.sample.isUsable ? account.resets : nil
            return result
        }
    }
    var hasUsageFailure: Bool {
        let covered = Set(groups.filter { $0.provider == .codex && !$0.sample.stale }.flatMap { $0.hosts.map(\.host.id) })
        return hosts.contains { $0.error != nil && !covered.contains($0.id) }
    }
    let router: RouterAccountDirectory
    let names: AccountNameStore
    let resetRedemptions: AccountResetRedemptions
    @ObservationIgnored private let store: AccountDirectoryStore
    @ObservationIgnored private var clients: [UUID: AccountAPIClient] = [:]
    @ObservationIgnored private let routes: @MainActor @Sendable (GatewayHostConfiguration) -> GatewayRoutes?
    @ObservationIgnored private let isConnected: @MainActor @Sendable (UUID) -> Bool
    @ObservationIgnored private var epochs: [UUID: UUID] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var taskIDs: [UUID: UUID] = [:]
    @ObservationIgnored private var foreground: Task<Void, Never>?

    init(defaults: UserDefaults, storage: HostStorage = .live,
         beginBackgroundExecution: @escaping AccountResetRedemptions.BeginBackgroundExecution,
         routes: @escaping @MainActor @Sendable (GatewayHostConfiguration) -> GatewayRoutes?,
         isConnected: @escaping @MainActor @Sendable (UUID) -> Bool) {
        self.routes = routes
        self.isConnected = isConnected
        router = RouterAccountDirectory(storage: storage, beginBackgroundExecution: beginBackgroundExecution, routes: routes,
                                        isConnected: isConnected)
        resetRedemptions = AccountResetRedemptions(storage: storage, provider: .codex, beginBackgroundExecution: beginBackgroundExecution)
        store = AccountDirectoryStore(storage: storage)
        names = AccountNameStore(defaults: defaults)
        names.onRename = { [weak self] in self?.regroup() }
    }

    private func regroup() {
        let regrouped = Self.group(hosts, names: names)
        if hostGroups != regrouped { hostGroups = regrouped }
        resetRedemptions.retainAccounts(Set(regrouped.map(\.id)))
    }

    static func group(_ hosts: [HostAccounts], names: AccountNameStore) -> [AccountGroup] {
        let rows = hosts.flatMap { host in
            host.accounts.filter { $0.isDefault }.map { HostAccount(host: host.host, account: $0) }
        }
        // Unverified hosts remain distinct. A physical host does not add quota.
        let grouped = Dictionary(grouping: rows) { row in
            if row.account.provider == .claude { return "claude:\(row.host.id.uuidString)" }
            return row.account.identity.map { row.account.provider.groupID(for: $0) } ?? "\(row.account.provider.rawValue):\(row.id)"
        }
        return grouped.compactMap { key, rows -> AccountGroup? in
            guard let sample = rows.map(\.account).max(by: { left, right in
                if left.isUsable != right.isUsable { return !left.isUsable }
                if left.stale != right.stale { return left.stale }
                return (left.observedAt ?? 0) < (right.observedAt ?? 0)
            }) else { return nil }
            return AccountGroup(id: key, provider: sample.provider,
                                title: sample.provider == .claude ? rows[0].host.displayName : names.displayName(provider: sample.provider, identity: sample.identity),
                                hosts: rows.sorted { $0.id < $1.id }, sample: sample)
        }.sorted { left, right in
            if left.provider != right.provider { return left.provider.rawValue < right.provider.rawValue }
            if left.title != right.title { return left.title.localizedStandardCompare(right.title) == .orderedAscending }
            return left.id < right.id
        }
    }

    func reconcile(_ configured: [GatewayHostConfiguration]) {
        for previous in hosts where !configured.contains(where: { $0.id == previous.id && $0.hasSameConnection(as: previous.host) }) {
            resetRedemptions.retire(hostID: previous.id)
        }
        resetRedemptions.retainHosts(Set(configured.map(\.id)))
        if router.reconcile(configured), foreground != nil { router.requestRead() }
        let ids = Set(configured.map(\.id))
        for host in hosts where !ids.contains(host.id) {
            tasks.removeValue(forKey: host.id)?.cancel()
            clients.removeValue(forKey: host.id)
            epochs.removeValue(forKey: host.id)
        }
        hosts = configured.map { host in
            if let previous = hosts.first(where: { $0.id == host.id }), previous.host.hasSameConnection(as: host) {
                return HostAccounts(host: host, accounts: previous.accounts, managedCodex: previous.managedCodex, error: previous.error,
                                    isRefreshing: previous.isRefreshing)
            }
            tasks.removeValue(forKey: host.id)?.cancel()
            clients[host.id] = AccountAPIClient(host: host) { [routes] in routes(host) }
            epochs[host.id] = UUID()
            return HostAccounts(host: host)
        }
        regroup()
    }

    func restore() async {
        await resetRedemptions.restore()
        await router.resetRedemptions.restore()
        for hostID in hosts.map(\.id) {
            let epoch = epochs[hostID]
            guard let cached = await store.load(hostID: hostID), epochs[hostID] == epoch,
                  let index = hosts.firstIndex(where: { $0.id == hostID }), hosts[index].accounts.isEmpty else { continue }
            hosts[index].managedCodex = cached.managedCodex
            hosts[index].accounts = cached.accounts.filter(\.isDefault).map { account in
                var stale = account
                stale.stale = true
                return stale
            }
        }
        regroup()
    }

    func redeemReset(groupID: String, offer: AccountResetOffer) async {
        guard let group = groups.first(where: { $0.id == groupID }), group.provider == .codex,
              let original = hostGroups.first(where: { $0.id == groupID }),
              let row = group.hosts.first(where: { $0.account == original.sample && $0.account.isUsable }),
              !group.sample.stale, group.sample.resets?.state == .known,
              group.sample.resets?.offers?.contains(offer) == true, offer.canUse(now: .now) else { return }
        await resetRedemptions.redeem(accountID: groupID, accountName: group.title, hostID: row.host.id,
            gatewayAccountID: row.account.id, offer: offer,
            operation: { [weak self] attempt in
                guard let self else { throw CancellationError() }
                guard let sample = groups.first(where: { $0.id == groupID })?.sample, !sample.stale,
                      sample.resets?.state == .known, sample.resets?.offers?.contains(offer) == true,
                      offer.canUse(now: .now) else {
                    throw ResetRedemptionError.rejected("Reset offer changed. Refresh this account.")
                }
                return try await submitCodexReset(groupID: groupID, attempt: attempt)
            }, refresh: { [weak self] in await self?.refreshAfterReset() })
    }

    func retryReset(groupID: String) async {
        await resetRedemptions.retry(accountID: groupID,
            operation: { [weak self] attempt in
                guard let self else { throw CancellationError() }
                return try await submitCodexReset(groupID: groupID, attempt: attempt)
            }, refresh: { [weak self] in await self?.refreshAfterReset() })
    }

    private func submitCodexReset(groupID: String, attempt: ResetRedemptionAttempt) async throws -> AccountResetRedemptionResult {
        typealias Gateway = (host: GatewayHostConfiguration, account: ProviderAccountSnapshot, client: AccountAPIClient)
        let gateways = hosts.compactMap { host -> Gateway? in
            guard let account = host.accounts.first(where: { $0.id == attempt.gatewayAccountID && $0.provider == .codex }),
                  account.identity.map({ AgentProvider.codex.groupID(for: $0) }) == groupID,
                  let client = clients[host.id] else { return nil }
            return (host.host, account, client)
        }
        guard !gateways.isEmpty else {
            let inventoried = hosts.contains { host in
                host.error == nil && host.accounts.contains { $0.provider == .codex && !$0.stale }
            }
            let message = "Codex account unavailable."
            throw inventoried ? ResetRedemptionError.rejected(message) : ResetRedemptionError.unavailable(message)
        }
        let ranked = ResetRedemptionFailover.ranked(gateways, preferred: attempt.hostID, id: \.host.id, isConnected: isConnected)
        return try await ResetRedemptionFailover.submit(through: ranked, name: { $0.host.displayName }) { gateway in
            try await gateway.client.redeemCodexReset(account: gateway.account, attempt: attempt)
        }
    }

    private func resumeResets(fence: UUID) {
        resetRedemptions.resume(now: .now, fence: fence, operation: { [weak self] groupID, attempt in
            guard let self else { throw CancellationError() }
            return try await submitCodexReset(groupID: groupID, attempt: attempt)
        }, refresh: { [weak self] in await self?.refreshAfterReset() })
    }

    private func refreshAfterReset() async {
        for hostID in hosts.map(\.id) {
            tasks.removeValue(forKey: hostID)?.cancel()
            taskIDs.removeValue(forKey: hostID)
        }
        await refreshCodex(interactive: true)
    }

    private var hasManagedCodex: Bool {
        hosts.contains(where: \.managedCodex) || router.state.list?.codexAccounts?.isEmpty == false
    }

    func refresh(interactive: Bool = false) async {
        let codexFence = resetRedemptions.admission
        let claudeFence = router.resetRedemptions.admission
        let scope: RouterAccountRead = hasManagedCodex || hosts.contains(where: { $0.accounts.isEmpty }) ? .all : .claude
        await resetRedemptions.restore()
        resumeResets(fence: codexFence)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.router.refresh(interactive ? scope : .cached, resumingResetsWithin: claudeFence) }
            group.addTask {
                await self.refreshHosts(interactive: interactive)
                await self.resumeResets(fence: codexFence)
            }
        }
    }

    func refreshCodex(interactive: Bool) async {
        await resetRedemptions.restore()
        async let reads: Void = refreshHosts(interactive: interactive)
        if interactive {
            if !hasManagedCodex { await reads }
            if hasManagedCodex { await router.refresh(.codex) }
        }
        await reads
    }

    private func refreshHosts(interactive: Bool) async {
        let candidates = Dictionary(grouping: hosts.filter { !interactive || !$0.managedCodex }) { host in
            let identity = host.accounts.first { $0.provider == .codex && $0.isDefault }?.identity
            return interactive ? identity?.key ?? host.id.uuidString : host.id.uuidString
        }.values.map { group in
            group.map(\.id).sorted { isConnected($0) && !isConnected($1) }
        }
        for offset in stride(from: 0, to: candidates.count, by: 3) {
            let batch = candidates[offset..<min(candidates.count, offset + 3)]
            await withTaskGroup(of: Void.self) { group in
                for ids in batch {
                    group.addTask { await self.refreshFirstAvailable(ids, interactive: interactive) }
                }
            }
        }
    }

    private func refreshFirstAvailable(_ ids: [UUID], interactive: Bool) async {
        for id in ids {
            guard !Task.isCancelled else { return }
            await refresh(hostID: id, interactive: interactive)
            if let host = hosts.first(where: { $0.id == id }), host.error == nil,
               host.accounts.contains(where: { $0.provider == .codex && !$0.stale }) { return }
        }
    }

    private func refresh(hostID: UUID, interactive: Bool) async {
        guard let client = clients[hostID], let epoch = epochs[hostID] else { return }
        if let task = tasks[hostID] {
            await task.value
            guard interactive, !Task.isCancelled, epochs[hostID] == epoch else { return }
            if let next = tasks[hostID] { await next.value; return }
        }
        let taskID = UUID()
        taskIDs[hostID] = taskID
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            guard !Task.isCancelled else { return }
            setRefreshing(true, hostID: hostID)
            defer {
                if epochs[hostID] == epoch, taskIDs[hostID] == taskID {
                    setRefreshing(false, hostID: hostID)
                    tasks.removeValue(forKey: hostID)
                    taskIDs.removeValue(forKey: hostID)
                }
            }
            do {
                let response = try await client.refreshedDirectory(interactive: interactive)
                try await accept(response, hostID: hostID, epoch: epoch)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, taskIDs[hostID] == taskID, epochs[hostID] == epoch,
                      let index = hosts.firstIndex(where: { $0.id == hostID }) else { return }
                var failed = hosts[index]
                failed.error = error.localizedDescription
                for account in failed.accounts.indices {
                    failed.accounts[account].stale = true
                    failed.accounts[account].error = failed.error
                    if failed.accounts[account].state == .ready { failed.accounts[account].state = .unavailable }
                }
                hosts[index] = failed
                regroup()
            }
        }
        tasks[hostID] = task
        await task.value
    }

    private func accept(_ received: AccountDirectoryResponse, hostID: UUID, epoch: UUID) async throws {
        try Task.checkCancellation()
        guard epochs[hostID] == epoch, let index = hosts.firstIndex(where: { $0.id == hostID }) else { throw CancellationError() }
        var response = received
        response.accounts = response.accounts.filter(\.isDefault)
        var updated = hosts[index]
        guard updated.accounts != response.accounts || updated.managedCodex != response.managedCodex || updated.error != nil else { return }
        updated.managedCodex = response.managedCodex
        updated.accounts = response.accounts
        updated.error = nil
        hosts[index] = updated
        regroup()
        try await store.save(response, hostID: hostID)
    }

    private func setRefreshing(_ refreshing: Bool, hostID: UUID) {
        guard let index = hosts.firstIndex(where: { $0.id == hostID }) else { return }
        hosts[index].isRefreshing = refreshing
    }
    func routesBecameAvailable(for hostIDs: Set<UUID>) {
        guard foreground != nil, !hostIDs.isEmpty else { return }
        foreground?.cancel()
        foreground = nil
        startForeground()
    }

    func startForeground() {
        guard foreground == nil else { return }
        foreground = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
            }
        }
    }
    func stop() {
        stopForeground()
        resetRedemptions.stop()
        router.resetRedemptions.stop()
    }

    func stopForeground() {
        resetRedemptions.revokeAdmission()
        router.resetRedemptions.revokeAdmission()
        router.stopReading()
        foreground?.cancel(); foreground = nil
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        taskIDs.removeAll()
        for index in hosts.indices { hosts[index].isRefreshing = false }
    }
}
