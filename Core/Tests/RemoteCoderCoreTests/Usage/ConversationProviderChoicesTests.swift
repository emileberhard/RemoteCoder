import Foundation
import Testing
@testable import RemoteCoderCore

struct ConversationProviderChoicesTests {
    @Test func readsNamedOptionsBudgetsAndSubscriptionUsage() throws {
        let wire = #"""
        {"routes":{"antigravity_default":null,"antigravity_pinned":"future-route"},"gemini_route":"subscription",
         "claude":["legacy-fetch"],"codex":["copilot"],
         "route_options":{
           "claude":[],
           "codex":[{"id":"copilot","name":"Stretch Copilot"}],
           "gemini":[
             {"id":"subscription","name":"Google AI Pro",
              "quota":[{"id":"weekly","label":"Weekly","usedPercent":45}],
              "credits":{"remaining_credits":12.5,"observed_at":1796323200}},
             {"id":"future-route","name":"Future inference",
              "budget":{"limit_usd":50,"used_usd":null,"resets_at":"2027-01-01T00:00:00Z","editable":true}}]
         }}
        """#
        let choices = try JSONDecoder().decode(ConversationProviderChoices.self, from: Data(wire.utf8))
        #expect(choices.options(for: .claude).isEmpty)
        #expect(choices.options(for: .codex).map(\.name) == ["Stretch Copilot"])
        let gemini = choices.options(for: .antigravity)
        #expect(gemini.map(\.name) == ["Google AI Pro", "Future inference"])
        #expect(choices.geminiRoute == "subscription")
        #expect(gemini.first?.quota?.first?.remainingPercent == 55)
        #expect(choices.editableBudgets.map(\.id) == ["future-route"])
        #expect(choices.editableBudgets.first?.budget?.limitUsd == 50)
        #expect(choices.editableBudgets.first?.budget?.usedUsd == nil)
        #expect(choices.routeName(for: .historyFixture(id: "antigravity_pinned")) == "Future inference")
        #expect(choices.selection(for: "antigravity_default") == .useDefault)
    }

    @Test func partialReadPreservesKnownRoutesAndOnlyReplacesGeminiChoices() throws {
        let wire = #"""
        {"routes":{"claude_pinned":"copilot","codex_pinned":"chatgpt","antigravity_pinned":"openrouter"},
         "route_options":{
           "claude":[{"id":"copilot","name":"Stretch Copilot"}],
           "codex":[{"id":"chatgpt","name":"ChatGPT subscription"}],
           "gemini":[{"id":"openrouter","name":"OpenRouter"}]
         }}
        """#
        let outageWire = #"""
        {"routes":{},"route_options":{"gemini":[{"id":"subscription","name":"Google AI Pro"}]},
         "error":{"code":"router_unavailable","message":"Router unavailable"}}
        """#
        let previous = try JSONDecoder().decode(ConversationProviderChoices.self, from: Data(wire.utf8))
        let outage = try JSONDecoder().decode(ConversationProviderChoices.self, from: Data(outageWire.utf8))

        #expect(outage.preservingRouterChoices(from: nil).selection(for: "claude_pinned") == nil)
        #expect(outage.selection(for: "antigravity_fresh") == nil)
        #expect(outage.options(for: .codex).isEmpty)
        let retained = outage.preservingRouterChoices(from: previous)
        #expect(retained.error == "Router unavailable")
        #expect(retained.routeName(for: .historyFixture(id: "claude_pinned")) == "Stretch Copilot")
        #expect(retained.routeName(for: .historyFixture(id: "codex_pinned")) == "ChatGPT subscription")
        var switched = ConversationHeader.historyFixture(id: "claude_pinned")
        #expect(retained.offersChoice(for: switched))
        for (actions, offers) in [(#"["switch"]"#, false), (#"["switch","route"]"#, true)] {
            let header = #"{"threadId":"claude_pinned","cwd":"/tmp","revision":2,"observationMode":"gateway","switched":true,"actions":\#(actions),"selection":{"provider":"codex","model":"gpt","effort":"high","serviceTier":null,"summary":null}}"#
            switched.switching = try JSONDecoder().decode(ConversationSwitchHeader.self, from: Data(header.utf8))
            #expect(retained.offersChoice(for: switched) == offers)
        }
        var rerouted = retained
        rerouted.recordRoute("chatgpt", for: "claude_pinned")
        #expect(rerouted.routeName(for: switched) == "ChatGPT subscription")
        #expect(retained.selection(for: "claude_default") == .useDefault)
        #expect(retained.selection(for: "antigravity_pinned") == .select("openrouter"))
        #expect(retained.options(for: .antigravity).map(\.id) == ["subscription"])
    }

    @Test func routeWritesDistinguishSelectUseDefaultAndLeaveAlone() throws {
        let model = ModelOption.unlisted(id: "antigravity/gemini-4-argon", modelProvider: nil, reportedEffort: nil,
                                         reportedSpeed: nil, provider: .antigravity)
        let modelEdit = ConversationSettingsUpdate(threadID: "thread", model: model,
                                                   reasoning: .automatic, speedState: .selection(nil))
        let encoded = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(modelEdit))
        #expect(encoded["route"] == nil)
        for (change, value) in [(ConversationSettingsUpdate.RouteChange.useDefault, JSONValue.null),
                                (.select("future-route"), .string("future-route"))] {
            let update = ConversationSettingsUpdate.RouteEdit(threadId: "thread", route: change)
            let fields = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(update))
            #expect(fields == ["threadId": .string("thread"), "route": value])
            let response = try JSONEncoder().encode(["status": .string("applied"), "route": value])
            #expect(try JSONDecoder().decode(ConversationSettingsUpdateResponse.self, from: response).route == change)
        }
    }
}
