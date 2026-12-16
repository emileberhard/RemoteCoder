import Foundation
import Testing
@testable import RemoteCoderCore

struct ClaudeRouterAccountTests {
    @Test func automaticMarksDistinguishGeneralAndModelChoices() throws {
        var response = list(selected: "one", observed: 9000, used: 30)
        #expect(response.models == nil)
        #expect(response.automaticMarks(for: "one") == ["Automatic"])
        #expect(response.automaticMarks(for: "two").isEmpty)
        response.models = []
        #expect(response.automaticMarks(for: "one") == ["Automatic"])
        response.models = [.init(model: "fable", automatic: "two", availableAt: nil)]
        try response.validate()
        #expect(response.automaticMarks(for: "one") == ["Others"])
        #expect(response.automaticMarks(for: "two") == ["Fable"])
        response.models = [.init(model: "fable", automatic: "one", availableAt: nil)]
        #expect(response.automaticMarks(for: "one") == ["Automatic"])
        #expect(response.automaticMarks(for: "two").isEmpty)
        response.models = [
            .init(model: "fable", automatic: "one", availableAt: nil),
            .init(model: "sonnet", automatic: "one", availableAt: nil),
        ]
        #expect(response.automaticMarks(for: "one") == ["Automatic"])
        response.models = [
            .init(model: "sonnet", automatic: "one", availableAt: nil),
            .init(model: "fable", automatic: "two", availableAt: nil),
        ]
        #expect(response.automaticMarks(for: "one") == ["Others", "Sonnet"])
        #expect(response.automaticMarks(for: "two") == ["Fable"])
        response.models = [.init(model: "fable", automatic: nil, availableAt: 18000)]
        try response.validate()
        #expect(response.automaticMarks(for: "one") == ["Others"])
        #expect(response.automaticMarks(for: "two").isEmpty)
        response.models = [.init(model: "fable", automatic: "unknown", availableAt: nil)]
        #expect(throws: AccountServiceError.self) { try response.validate() }
    }

    @Test func latestWholeResponseReplacesOldUsageCredentialsAndMembership() throws {
        var state = ClaudeRouterAccountState()
        try state.accept(list(selected: "one", observed: 200, used: 70))
        let restarted = ClaudeRouterAccountList(automatic: "two", preference: nil, accounts: [
            ClaudeRouterAccount(id: "two", label: "two@example.com", plan: "max", shared: true,
                credential: .rejected, availability: .unavailable, availableAt: nil, windows: [], observedAt: nil)
        ])
        try state.accept(restarted)
        #expect(state.accounts.map(\.id) == ["two"])
        #expect(state.automatic == "two")
        #expect(state.preference == nil)
        #expect(state.accounts.first?.credential == .rejected)
        #expect(state.accounts.first?.observedAt == nil)
        #expect(state.accounts.first?.windows.isEmpty == true)
        let invalid = ClaudeRouterAccountList(automatic: "unknown", preference: nil, accounts: state.accounts)
        #expect(throws: AccountServiceError.self) { try state.accept(invalid) }
        #expect(state.accounts == restarted.accounts)
        #expect(state.automatic == "two")
    }

    @Test func absentUsageStaysUnknownAndShortWarningDependsOnPace() throws {
        let unknown = account(id: "one", observed: nil, windows: [])
        #expect(unknown.usageRows(now: Date(timeIntervalSince1970: 10000)).isEmpty)
        #expect(unknown.menuTitle(now: .distantPast) == "one@example.com · 5h — · Week —")
        let windows = [AccountUsageWindow(id: "five-hour", label: "Five hours", durationMinutes: 300,
            usedPercent: 80, resetsAt: 18000, model: nil),
            AccountUsageWindow(id: "weekly", label: "Weekly", durationMinutes: 10080,
                usedPercent: 35, resetsAt: 604800, model: nil)]
        let sample = account(id: "one", observed: 9000, windows: windows)
        let rows = sample.usageRows(now: Date(timeIntervalSince1970: 9000))
        #expect(rows.first { $0.kind == .weekly }?.remainingPercent == 65)
        #expect(rows.first { $0.kind == .fiveHour }?.runOutWarning != nil)
        #expect(sample.usageRows(now: Date(timeIntervalSince1970: 9901)).allSatisfy { $0.isStale })
        #expect(sample.usageRows(now: Date(timeIntervalSince1970: 9900)).allSatisfy { !$0.isStale })
    }

    @Test func aWindowObservationDecidesStalenessWhileTheAccountObservationPacesTheWarning() {
        let window = AccountUsageWindow(id: "five-hour", label: "Five hours", durationMinutes: 300,
            usedPercent: 80, resetsAt: 18000, model: nil, observedAt: 9800)
        let row = account(id: "one", observed: 9000, windows: [window]).usageRow(for: window, now: Date(timeIntervalSince1970: 10500))
        #expect(row.id == "claude-one-five-hour")
        #expect(!row.isStale)
        #expect(row.remainingPercent == 20)
        #expect(row.runOutWarning?.lead == 6750)
    }

    @Test func modelLimitsKeepTheirOwnRowAndTierNamesThePlan() throws {
        let windows = [AccountUsageWindow(id: "weekly", label: "Weekly", durationMinutes: 10080,
            usedPercent: 50, resetsAt: 604800, model: nil),
            AccountUsageWindow(id: "fable-weekly", label: "Fable weekly", durationMinutes: 10080,
                usedPercent: 100, resetsAt: 604800, model: "fable", observedAt: 7000)]
        let sample = account(id: "one", observed: 9000, windows: windows)
        let rows = sample.usageRows(now: Date(timeIntervalSince1970: 9000))
        #expect(rows.map(\.title) == ["Weekly", "Fable weekly"])
        #expect(rows.map(\.kind) == [.weekly, .other])
        #expect(rows.map(\.isStale) == [false, true])
        #expect(sample.menuTitle(now: Date(timeIntervalSince1970: 9000)) == "one@example.com · 5h — · Week 50%")
        #expect(sample.planTitle == "Max")
        let data = Data(#"""
        {"id":"one","label":"one@example.com","plan":"max","tier":"max_20x","shared":false,"credential":"ready","availability":"available","availableAt":null,"windows":[],"observedAt":null}
        """#.utf8)
        #expect(try JSONDecoder().decode(ClaudeRouterAccount.self, from: data).planTitle == "Max 20x")
    }

    @Test func inventoryDecodesRouterPolicyAndStrictStates() throws {
        let data = Data(#"""
        {"automatic":"one","preference":null,"accounts":[{"id":"one","label":"one@example.com","plan":"max","shared":true,"credential":"rejected","availability":"cooling","availableAt":18000,"windows":[],"observedAt":null}]}
        """#.utf8)
        let response = try JSONDecoder().decode(ClaudeRouterAccountList.self, from: data)
        try response.validate()
        #expect(response.automatic == "one")
        #expect(response.models == nil)
        #expect(response.preference == nil)
        #expect(response.accounts.first?.plan == "max")
        #expect(response.accounts.first?.shared == true)
        #expect(response.accounts.first?.credential == .rejected)
        #expect(response.accounts.first?.availability == .cooling)
        #expect(response.accounts.first?.availableAt == 18000)
        let invalid = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "rejected", with: "expired").utf8)
        let expired = try JSONDecoder().decode(ClaudeRouterAccountList.self, from: invalid)
        #expect(throws: AccountServiceError.self) { try expired.validate() }
        var directory = response
        directory.codexAccounts = expired.accounts
        try directory.validate()
        #expect(directory.codexAccounts?.first?.notice == "Sign-in required")
    }

    @Test
    func routeOptionsAreProviderSpecificAndCanContainNewRoutes() throws {
        var directory = list(selected: "one", observed: 10, used: 20)
        let other = "another-provider"
        directory.claudeRouteOptions = ["subscription", "anthropic", other]
        directory.codexRouteOptions = ["subscription", "chatgpt", "openrouter"]
        directory.claudeRouteId = other
        directory.codexRouteId = "openrouter"

        let decoded = try JSONDecoder().decode(ClaudeRouterAccountList.self, from: JSONEncoder().encode(directory))
        #expect(decoded.confirms(.claude(.route(other))))
        #expect(decoded.offers(.claude(.route(other))))
        #expect(!decoded.offers(.codex(other)))
        #expect(decoded.offers(.codex("openrouter")))
        #expect(decoded.confirms(.codex("openrouter")))
        #expect(!decoded.offers(.claude(.openrouter)))
        let request = try JSONEncoder().encode(ClaudeAccountPreference(.route(other)))
        #expect(try JSONDecoder().decode([String: String].self, from: request) == ["route": other])
    }

    @Test(arguments: [(.automatic, .null), (.account("one"), .string("one")), (.copilot, .string("copilot"))] as [(ClaudeChoice, JSONValue)])
    func preferenceRequestPreservesAutomaticAsExplicitNull(_ choice: ClaudeChoice, _ account: JSONValue) throws {
        let data = try JSONEncoder().encode(ClaudeAccountPreference(choice))
        #expect(try JSONDecoder().decode(JSONValue.self, from: data) == .object(["account": account]))
    }

    @Test func routesAndCopilotStayUnknownUntilTheGatewayReportsThem() throws {
        let account = #"{"id":"one","label":"one@example.com","plan":"max","shared":false,"credential":"ready","availability":"available","availableAt":null,"windows":[],"observedAt":null}"#
        let older = try JSONDecoder().decode(ClaudeRouterAccountList.self,
            from: Data(#"{"automatic":"one","preference":null,"accounts":[\#(account)]}"#.utf8))
        #expect(older.choice == .automatic)
        #expect(older.codexRoute == nil)
        #expect(older.copilot == nil)
        #expect(older.offers(.claude(.automatic)))
        #expect(!older.offers(.claude(.copilot)))
        #expect(!older.offers(.codex("copilot")))
        let current = try JSONDecoder().decode(ClaudeRouterAccountList.self, from: Data(#"""
        {"automatic":"one","models":[{"model":"fable","automatic":null,"availableAt":1796083200}],
         "preference":null,"route":"copilot","codexRoute":"subscription","codexAutomatic":"second","accounts":[\#(account)],
         "codexAccounts":[{"id":"second","label":"second@example.test","plan":"plus","shared":false,"credential":"ready","availability":"available","windows":[]}],
         "copilot":{"label":"octo","plan":"business","availability":"exhausted","availableAt":1796083200,"error":null,
           "budget":{"limitUsd":150,"spentUsd":150.25,"remainingUsd":0,"resetsAt":1796083200}}}
        """#.utf8))
        try current.validate()
        #expect(current.codexAccounts?.first?.planTitle == "Plus")
        #expect(current.automaticCodexAccount?.label == "second@example.test")
        var unlisted = current
        unlisted.codexAutomatic = "missing"
        #expect(throws: AccountServiceError.self) { try unlisted.validate() }
        #expect(!current.offers(.claude(.account("second"))))
        #expect(current.models == [.init(model: "fable", automatic: nil, availableAt: 1796083200)])
        #expect(current.choice == .copilot)
        #expect(current.confirms(.claude(.copilot)))
        #expect(!current.confirms(.claude(.automatic)))
        #expect(current.confirms(.codex("subscription")))
        #expect(current.offers(.codex("copilot")))
        let copilot = try #require(current.copilot)
        let row = try #require(copilot.usageRows(now: Date(timeIntervalSince1970: 1796000000)).first)
        #expect(row.kind == .monthly)
        #expect(row.remainingPercent == 0)
        #expect(row.valueText == "\(0.0.formatted(.currency(code: "USD").precision(.fractionLength(0)))) left")
        #expect(row.resetText != nil)
        #expect(copilot.availabilityText.hasPrefix("Exhausted until"))
        let unknown = CopilotRouterAccount(label: "octo", plan: "business", availability: .unavailable, availableAt: nil,
            error: "GitHub Copilot usage is unknown",
            budget: .init(limitUsd: 150, spentUsd: nil, remainingUsd: nil, resetsAt: nil))
        #expect(unknown.usageRows(now: .now).isEmpty)
        #expect(unknown.notice == "GitHub Copilot usage is unknown")
        #expect(unknown.menuTitle(named: "Stretch Copilot") == "Stretch Copilot")
        var negative = current
        negative.copilot = CopilotRouterAccount(label: "octo", plan: "business", availability: .available, availableAt: nil,
            error: nil, budget: .init(limitUsd: 150, spentUsd: -1, remainingUsd: 151, resetsAt: nil))
        #expect(throws: AccountServiceError.self) { try negative.validate() }
    }

    @Test func selectedAccountLimitsOnlyNativeClaudeFamilies() throws {
        let data = Data(#"""
        {"automatic":"one","preference":"one","accounts":[
         {"id":"one","label":"one@example.com","plan":"max","shared":false,"credential":"ready","availability":"available","availableAt":null,"windows":[],"observedAt":null,"models":["mythos","opus"],"cyberVerified":true},
         {"id":"two","label":"two@example.com","plan":"max","shared":false,"credential":"ready","availability":"available","availableAt":null,"windows":[],"observedAt":null}]}
        """#.utf8)
        var state = ClaudeRouterAccountState()
        try state.accept(JSONDecoder().decode(ClaudeRouterAccountList.self, from: data))
        #expect(state.accounts.map(\.cyberVerified) == [true, nil])
        let external = ModelOption.unlisted(id: "copilot/gemini-4-argon", modelProvider: .init(id: "copilot", name: "Copilot"),
                                            reportedEffort: nil, reportedSpeed: nil, provider: .claude)
        let codex = ModelOption.unlisted(id: "gpt-6", modelProvider: nil, reportedEffort: nil, reportedSpeed: nil)
        let sonnet = try #require(ClaudeModelCatalog.model(for: "sonnet"))
        let options = ClaudeModelCatalog.models + [external, codex]
        #expect(state.offeredModels(options, keeping: nil).map(\.id) == ["opus", "copilot/gemini-4-argon", "gpt-6"])
        #expect(state.offeredModels(options, keeping: sonnet).map(\.id).contains("sonnet"))
        try state.accept(JSONDecoder().decode(ClaudeRouterAccountList.self, from: Data(
            String(decoding: data, as: UTF8.self).replacingOccurrences(of: #""preference":"one""#, with: #""preference":"two""#).utf8)))
        #expect(state.offeredModels(options, keeping: nil) == options)
    }

    private func list(selected: String, observed: Double, used: Double) -> ClaudeRouterAccountList {
        ClaudeRouterAccountList(automatic: selected, preference: selected, accounts: ["one", "two"].map { id in
            account(id: id, observed: observed,
                windows: [.init(id: "weekly", label: "Weekly", durationMinutes: 10080,
                    usedPercent: used, resetsAt: 604800, model: nil)])
        })
    }

    private func account(id: String, observed: Double?, windows: [AccountUsageWindow]) -> ClaudeRouterAccount {
        ClaudeRouterAccount(id: id, label: "\(id)@example.com", plan: "max", shared: false,
            credential: .ready, availability: .available, availableAt: nil, windows: windows, observedAt: observed)
    }
}
