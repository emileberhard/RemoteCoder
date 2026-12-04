import Foundation
import Testing
@testable import RemoteCoderCore

struct ConversationProviderChoicesTests {
    @Test func gatewayNamesBudgetsAndSubscriptionUsageReplaceLegacyChoices() throws {
        let wire = #"""
        {"routes":{"antigravity_default":null,"antigravity_pinned":"future-route"},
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
        #expect(gemini.first?.quota?.first?.remainingPercent == 55)
        #expect(gemini.first?.credits?.remainingCredits == 12.5)
        #expect(choices.editableBudgets.map(\.id) == ["future-route"])
        #expect(choices.editableBudgets.first?.budget?.limitUsd == 50)
        #expect(choices.editableBudgets.first?.budget?.usedUsd == nil)
        #expect(choices.routeName(for: "antigravity_pinned") == "Future inference")
        #expect(choices.routes["antigravity_default"] == nil)
    }

    @Test func olderGatewayArraysKeepTheirNames() throws {
        let wire = #"{"routes":{"claude_a":"openrouter"},"claude":["openrouter"],"codex":["subscription","copilot"]}"#
        let choices = try JSONDecoder().decode(ConversationProviderChoices.self, from: Data(wire.utf8))
        #expect(choices.routeName(for: "claude_a") == "OpenRouter")
        #expect(choices.options(for: .codex).map(\.name) == ["Automatic", "Copilot"])
        #expect(choices.options(for: .antigravity).isEmpty)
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
