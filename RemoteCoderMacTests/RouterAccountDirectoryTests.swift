import Foundation
import Testing
@testable import RemoteCoder

@MainActor
struct RouterAccountDirectoryTests {
    @Test func appPreferencePublishesOnlyConfirmedResponseAndFailureKeepsOldAccount() async throws {
        let gateway = try FakeGatewayServer()
        let port = try await gateway.start()
        defer { Task { await gateway.stop() } }
        let host = GatewayHostConfiguration(id: UUID(), name: "Test gateway", hostname: "127.0.0.1", port: port,
                                            authToken: "test-token", transport: .trustedNetwork)
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let directory = RouterAccountDirectory(storage: temporary.storage, beginBackgroundExecution: { _ in {} }, routes: GatewayRoutes.isolated, isConnected: { _ in true })
        defer { directory.stopReading() }
        await gateway.setClaudeAccounts(list(selected: "one"), selection: list(selected: "two"), failsSelection: true)
        directory.reconcile([host])
        await directory.refresh(.cached)
        #expect(directory.state.preference == "one")
        await directory.select(.claude(.account("two")))
        #expect(directory.state.preference == "one")
        #expect(directory.error == "Preference could not be saved")
        await gateway.setClaudeAccounts(list(selected: "one"), selection: list(selected: "two"), failsSelection: false)
        await directory.select(.claude(.account("two")))
        #expect(directory.state.preference == "two")
        #expect(directory.error == nil)
        await directory.refresh(.claude)
        let requests = await gateway.routerHTTPRequests
        #expect(requests.map(\.path) == ["/claude/accounts", "/claude/accounts", "/claude/accounts/preference", "/claude/accounts", "/claude/accounts", "/claude/accounts/preference", "/claude/accounts/refresh"])
        let selection = try JSONDecoder().decode([String: String].self, from: requests[2].body)
        #expect(selection == ["account": "two"])
        #expect(requests[0].method == "GET")
        #expect(requests[2].method == "PUT")
        #expect(requests[6].method == "POST")
        #expect(String(data: requests[6].body, encoding: .utf8) == "{}")
    }

    @Test func managedRefreshUsesOneInventoryAndPreservesTheHostBinding() async throws {
        let gateway = try FakeGatewayServer()
        let port = try await gateway.start()
        defer { await gateway.stop() }
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let directory = AccountDirectory(defaults: .standard, storage: temporary.storage, beginBackgroundExecution: { _ in {} },
            routes: GatewayRoutes.isolated, isConnected: { _ in true })
        defer { directory.stop() }
        let host = configuration(name: "Mini", port: port)
        directory.reconcile([host])
        let identity = ProviderAccountIdentity(key: "verified", email: "one@example.test", workspace: "one")
        let snapshot = ProviderAccountSnapshot(id: "default-codex", provider: .codex, label: "Main", enabled: true,
            generation: 1, isDefault: true, identity: identity, plan: "plus", state: .ready, windows: [],
            observedAt: 100, stale: false, error: nil, activeTurns: 0, incomingCallRoutingId: nil)
        var hostInventory = AccountDirectoryResponse(schemaVersion: 2, accounts: [snapshot], refreshing: false)
        hostInventory.managedCodex = true
        await gateway.serveAccounts(hostInventory)
        await directory.refreshCodex(interactive: false)
        var inventory = list(selected: "one")
        inventory.codexAutomatic = "two"
        inventory.codexAccounts = ["one", "two"].map { id in
            ClaudeRouterAccount(id: id, label: id, plan: "pro", shared: false, credential: .ready,
                availability: .available, availableAt: nil, windows: [.init(id: "weekly", label: "Week",
                    durationMinutes: 10080, usedPercent: id == "one" ? 100 : 45, resetsAt: nil, model: nil)], observedAt: Date.now.timeIntervalSince1970)
        }
        await gateway.setClaudeAccounts(inventory, selection: nil, failsSelection: false)
        await directory.refreshCodex(interactive: true)
        let group = try #require(directory.groups.first)
        #expect(group.hosts.map(\.host.id) == [host.id])
        #expect(group.sample.identity == identity)
        #expect(group.sample.plan == "pro")
        #expect(group.sample.windows.first?.usedPercent == 100)
        #expect(!group.sample.stale)
        #expect(directory.router.state.list?.codexAccounts?.last?.plan == "pro")
        let usage = CodexUsage(directory: directory, hostID: host.id)
        let accounts = try #require(usage.accounts)
        #expect(accounts.hosted.count == 1)
        #expect(accounts.additional.map(\.id) == ["two"])
        #expect(accounts.comparison.map(\.title) == ["one@example.test", "two"])
        #expect(accounts.comparison.map { $0.rows.map(\.remainingPercent) } == [[0], [55]])
        #expect(accounts.comparison.map(\.marks) == [[], ["Automatic"]])
        #expect(usage.title == "two")
        #expect(usage.rows.first?.remainingPercent == 55)
        inventory.codexAutomatic = "one"
        inventory.codexAccounts?[0].usageError = "Check failed"
        await gateway.setClaudeAccounts(inventory, selection: nil, failsSelection: false)
        await directory.refresh(interactive: true)
        #expect(directory.groups.first?.sample.usageNotice?.hasPrefix("Check failed") == true)
        let switched = CodexUsage(directory: directory, hostID: host.id)
        #expect(switched.title == "one@example.test")
        #expect(switched.rows.first?.isStale == true)
        #expect(switched.accounts?.comparison.map(\.marks) == [["Automatic"], []])
        let requests = await gateway.routerHTTPRequests
        #expect(requests.map(\.path) == ["/claude/accounts/refresh", "/claude/accounts/refresh"])
        let scopes = try requests.map { try JSONDecoder().decode([String: String].self, from: $0.body)["scope"] }
        #expect(scopes == ["codex", "all"])
        var partial = list(selected: "two")
        partial.codexInventoryError = "Codex account list unavailable"
        await gateway.setClaudeAccounts(partial, selection: nil, failsSelection: false)
        await directory.refresh(interactive: true)
        #expect(directory.router.state.automatic == "two")
        #expect(directory.router.state.list?.codexAccounts?.last?.usageError == partial.codexInventoryError)
        #expect(directory.groups.first?.sample.windows.first?.usedPercent == 100)
        #expect(directory.groups.first?.sample.stale == true)
    }

    @Test func explicitRefreshStillProbesWhenAReadIsAlreadyRunning() async throws {
        let gateway = try FakeGatewayServer()
        let port = try await gateway.start()
        defer { Task { await gateway.stop() } }
        await gateway.setClaudeAccounts(list(selected: "one"), selection: nil, failsSelection: false)
        await gateway.holdClaudeRead()
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let directory = RouterAccountDirectory(storage: temporary.storage, beginBackgroundExecution: { _ in {} }, routes: GatewayRoutes.isolated, isConnected: { _ in true })
        defer { directory.stopReading() }
        directory.reconcile([GatewayHostConfiguration(id: UUID(), name: "Test gateway", hostname: "127.0.0.1",
            port: port, authToken: "test-token", transport: .trustedNetwork)])
        async let read: Void = directory.refresh(.cached)
        await gateway.waitForClaudeRead()
        async let refresh: Void = directory.refresh(.claude)
        await gateway.releaseClaudeRead()
        await read
        await refresh
        let requests = await gateway.routerHTTPRequests
        #expect(requests.map(\.path) == ["/claude/accounts", "/claude/accounts/refresh"])
    }

    @Test func partialHostFailureKeepsRouterAvailableAndRemovalIsAuthoritative() async throws {
        let first = try FakeGatewayServer()
        let second = try FakeGatewayServer()
        let firstPort = try await first.start()
        let secondPort = try await second.start()
        defer { Task { await first.stop(); await second.stop() } }
        await first.setClaudeAccounts(list(selected: "one"), selection: nil, failsSelection: false)
        await second.failClaudeRead(true)
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let directory = RouterAccountDirectory(storage: temporary.storage, beginBackgroundExecution: { _ in {} }, routes: GatewayRoutes.isolated, isConnected: { _ in true })
        defer { directory.stopReading() }
        directory.reconcile([configuration(name: "Mini", port: firstPort), configuration(name: "Book", port: secondPort)])
        await directory.refresh(.cached)
        #expect(directory.error == nil)
        #expect(directory.canSelect)
        let removed = ClaudeRouterAccountList(automatic: "two", preference: nil, accounts: [
            ClaudeRouterAccount(id: "two", label: "two@example.com", plan: "max", shared: false,
                credential: .rejected, availability: .unavailable, availableAt: nil, windows: [], observedAt: nil)
        ])
        await first.setClaudeAccounts(removed, selection: nil, failsSelection: false)
        await directory.refresh(.cached)
        #expect(directory.accounts.map(\.id) == ["two"])
        #expect(directory.effectiveAccount?.credential == .rejected)
        #expect(directory.error == nil)
        await first.failClaudeRead(true)
        await directory.refresh(.cached)
        #expect(directory.error == "Book: Router unavailable\nMini: Router unavailable")
        #expect(!directory.canSelect)
        #expect(directory.accounts.map(\.id) == ["two"])
    }

    @Test func renameKeepsRouteAndPreflightFallsBackWithoutRetryingSelection() async throws {
        let first = try FakeGatewayServer()
        let second = try FakeGatewayServer()
        let firstPort = try await first.start()
        let secondPort = try await second.start()
        defer { Task { await first.stop(); await second.stop() } }
        await first.setClaudeAccounts(list(selected: "one"), selection: list(selected: "two"), failsSelection: false)
        await second.setClaudeAccounts(list(selected: "one"), selection: list(selected: "two"), failsSelection: false)
        await second.failClaudeRead(true)
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let directory = RouterAccountDirectory(storage: temporary.storage, beginBackgroundExecution: { _ in {} }, routes: GatewayRoutes.isolated, isConnected: { _ in true })
        defer { directory.stopReading() }
        var preferred = configuration(name: "Mini", port: firstPort)
        let fallback = configuration(name: "Book", port: secondPort)
        directory.reconcile([preferred, fallback])
        await directory.refresh(.cached)
        preferred.name = "Renamed Mini"
        directory.reconcile([preferred, fallback])
        #expect(directory.canSelect)
        #expect(!directory.isRefreshing)
        await first.failClaudeRead(true)
        await second.failClaudeRead(false)
        await directory.select(.claude(.account("two")))
        #expect(directory.state.preference == "two")
        #expect(directory.error == nil)
        let firstRequests = await first.routerHTTPRequests
        let secondRequests = await second.routerHTTPRequests
        #expect(firstRequests.map(\.path) == ["/claude/accounts", "/claude/accounts"])
        #expect(secondRequests.map(\.path) == ["/claude/accounts", "/claude/accounts", "/claude/accounts/preference"])
    }

    @Test func lostSelectionResponseReconcilesCommittedSelectionWithoutAnotherPut() async throws {
        let gateway = try FakeGatewayServer()
        let port = try await gateway.start()
        defer { Task { await gateway.stop() } }
        await gateway.setClaudeAccounts(list(selected: "one"), selection: list(selected: "two"), failsSelection: false)
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let directory = RouterAccountDirectory(storage: temporary.storage, beginBackgroundExecution: { _ in {} }, routes: GatewayRoutes.isolated, isConnected: { _ in true })
        defer { directory.stopReading() }
        directory.reconcile([configuration(name: "Mini", port: port)])
        await directory.refresh(.cached)
        await gateway.dropClaudeSelectionResponse()
        await directory.select(.claude(.account("two")))
        #expect(directory.state.preference == "two")
        #expect(directory.error == nil)
        let requests = await gateway.routerHTTPRequests
        #expect(requests.filter { $0.path == "/claude/accounts/preference" }.count == 1)
        #expect(requests.last?.path == "/claude/accounts")
    }

    @Test func foregroundOwnerReadsConnectionEditsAndBackgroundReconciliationStaysOffline() async throws {
        let gateway = try FakeGatewayServer()
        let port = try await gateway.start()
        let temporary = TemporaryHostStorage()
        let owner = AccountDirectory(defaults: temporary.defaults, storage: temporary.storage, beginBackgroundExecution: { _ in {} }, routes: GatewayRoutes.isolated, isConnected: { _ in true })
        let directory = owner.router
        defer { owner.stopForeground(); temporary.cleanUp(); Task { await gateway.stop() } }
        await gateway.setClaudeAccounts(list(selected: "one"), selection: nil, failsSelection: false)
        var host = configuration(name: "Mini", port: port)
        owner.reconcile([host])
        #expect(!directory.isRefreshing)
        #expect(await gateway.connectionCount == 0)
        owner.startForeground()
        #expect(await waitUntil { directory.canSelect })
        #expect(await gateway.routerHTTPRequests.count == 1)
        await gateway.holdClaudeRead()
        host.authToken = "changed-token"
        owner.reconcile([host])
        await gateway.waitForClaudeRead()
        owner.stopForeground()
        #expect(!directory.isRefreshing)
        await gateway.releaseClaudeRead()
        host.authToken = "background-token"
        owner.reconcile([host])
        #expect(!directory.isRefreshing)
        await directory.select(.claude(.account("unknown")))
        #expect(directory.error == "Claude account unavailable.")
        owner.startForeground()
        #expect(await waitUntil { await gateway.routerHTTPRequests.count == 3 && !directory.isRefreshing })
    }

    @Test func copilotRoutesAreOfferedOnlyWhenReportedAndConfirmedByTheirRoute() async throws {
        let gateway = try FakeGatewayServer()
        let port = try await gateway.start()
        defer { Task { await gateway.stop() } }
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let directory = RouterAccountDirectory(storage: temporary.storage, beginBackgroundExecution: { _ in {} }, routes: GatewayRoutes.isolated, isConnected: { _ in true })
        defer { directory.stopReading() }
        directory.reconcile([configuration(name: "Mini", port: port)])
        await gateway.setClaudeAccounts(list(selected: "one"), selection: nil, failsSelection: false)
        await directory.refresh(.cached)
        await directory.select(.claude(.copilot))
        #expect(directory.error == "copilot unavailable.")
        var routed = list(selected: "one")
        routed.route = "subscription"
        routed.codexRoute = "subscription"
        routed.copilot = CopilotRouterAccount(label: "octo", plan: "business", availability: .available, availableAt: nil,
            error: nil, budget: .init(limitUsd: 150, spentUsd: 30, remainingUsd: 120, resetsAt: nil))
        var codex = routed
        codex.codexRoute = "copilot"
        await gateway.setClaudeAccounts(routed, selection: codex, failsSelection: false)
        await directory.refresh(.cached)
        await directory.select(.codex("copilot"))
        #expect(directory.error == nil)
        #expect(directory.state.codexRoute == "copilot")
        #expect(directory.state.choice == .account("one"))
        let claude = ClaudeRouterAccountList(automatic: "one", preference: nil, accounts: codex.accounts,
            route: "copilot", codexRoute: "copilot", copilot: codex.copilot)
        await gateway.setClaudeAccounts(codex, selection: claude, failsSelection: false)
        await directory.select(.claude(.copilot))
        #expect(directory.error == nil)
        #expect(directory.state.choice == .copilot)
        #expect(directory.effectiveAccount == nil)
        let selections = await gateway.routerHTTPRequests.filter { $0.method == "PUT" }
        #expect(selections.map(\.path) == ["/codex/route", "/claude/accounts/preference"])
        #expect(try JSONDecoder().decode([String: String].self, from: selections[0].body) == ["route": "copilot"])
        #expect(try JSONDecoder().decode([String: String].self, from: selections[1].body) == ["account": "copilot"])
    }

    @Test func routerOutagePreservesSelectionsAndUpdatesSubscriptionChoices() async throws {
        let gateway = try FakeGatewayServer()
        let port = try await gateway.start()
        defer { await gateway.stop() }
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }
        let directory = RouterAccountDirectory(storage: temporary.storage, beginBackgroundExecution: { _ in {} },
            routes: GatewayRoutes.isolated, isConnected: { _ in true })
        let host = configuration(name: "Mini", port: port)
        directory.reconcile([host])
        let unavailable = #"""
        {"routes":{},"route_options":{"gemini":[{"id":"subscription","name":"Google AI Pro"}]},
         "error":{"code":"router_unavailable","message":"Router unavailable"}}
        """#
        await gateway.serveHTTP(method: "GET", path: "/conversation/provider", status: "503 Service Unavailable", body: unavailable)
        await directory.refreshConversationProviders()
        let cold = try #require(directory.conversationProviders[host.id])
        #expect(cold.selection(for: "claude_pinned") == nil)
        #expect(cold.options(for: .antigravity).map(\.id) == ["subscription"])

        await gateway.serveHTTP(method: "GET", path: "/conversation/provider", status: "200 OK", body: #"""
        {"routes":{"claude_pinned":"copilot","codex_pinned":"chatgpt"},
         "route_options":{"claude":[{"id":"copilot","name":"Stretch Copilot"}],
          "codex":[{"id":"chatgpt","name":"ChatGPT subscription"}],
          "gemini":[{"id":"subscription","name":"Google AI Pro"},{"id":"vertex","name":"Stretch Vertex"}]}}
        """#)
        await directory.refreshConversationProviders()
        await gateway.serveHTTP(method: "GET", path: "/conversation/provider", status: "503 Service Unavailable", body: unavailable)
        await directory.refreshConversationProviders()
        let retained = try #require(directory.conversationProviders[host.id])
        #expect(retained.error == "Router unavailable")
        #expect(retained.selection(for: "claude_pinned") == .select("copilot"))
        #expect(retained.options(for: .claude).map(\.name) == ["Stretch Copilot"])
        #expect(retained.selection(for: "codex_pinned") == .select("chatgpt"))
        #expect(retained.options(for: .codex).map(\.name) == ["ChatGPT subscription"])
        #expect(retained.selection(for: "claude_default") == .useDefault)
        #expect(retained.options(for: .antigravity).map(\.id) == ["subscription"])
    }

    @Test func budgetWriteAcceptsSuccessWhileProviderUsageIsUnknown() async throws {
        let gateway = try FakeGatewayServer()
        let port = try await gateway.start()
        defer { await gateway.stop() }
        let host = configuration(name: "Mini", port: port)
        await gateway.serveHTTP(method: "PUT", path: "/accounts/budgets/copilot", status: "200 OK", body: #"{"budget":null}"#)
        let client = AccountAPIClient(host: host) { GatewayRoutes.isolated(host) }
        try await client.setMonthlyBudget(62.5, route: "copilot")
    }

    private func configuration(name: String, port: Int) -> GatewayHostConfiguration {
        GatewayHostConfiguration(id: UUID(), name: name, hostname: "127.0.0.1", port: port,
            authToken: "test-token", transport: .trustedNetwork)
    }

    private func list(selected: String) -> ClaudeRouterAccountList {
        ClaudeRouterAccountList(automatic: selected, preference: selected, accounts: ["one", "two"].map { id in
            ClaudeRouterAccount(id: id, label: "\(id)@example.com", plan: "max", shared: false,
                credential: .ready, availability: .available, availableAt: nil, windows: [], observedAt: nil)
        })
    }
}
