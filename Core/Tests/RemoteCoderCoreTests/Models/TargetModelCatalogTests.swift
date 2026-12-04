import Foundation
import Testing
@testable import RemoteCoderCore

@MainActor
struct TargetModelCatalogTests {
    @Test func anUnreadCodexChoiceDoesNotClaimClaudeModelsAreHidden() throws {
        let defaults = try #require(UserDefaults(suiteName: "TargetModelCatalogTests.\(UUID())"))
        NewChatDefaults.recordModelSelection(ClaudeModelCatalog.fableModelID, defaults: defaults)
        let preferences = ModelPickerPreferences(defaults: defaults)
        let service = CodexModelCatalogService(directory: .temporaryDirectory) { _ in throw URLError(.notConnectedToInternet) }
        let catalog = TargetModelCatalog(service: service, preferences: preferences, defaults: defaults)

        #expect(catalog.newChatDefault(for: .codex, health: nil) == .listNotLoaded)
        #expect(catalog.newChatUnavailableReason(for: .codex) == "Codex models haven't loaded yet.")
        #expect(!catalog.options(for: .claude).isEmpty)
    }

    @Test func geminiModelsFollowTheirOwnVisibilityAndGatewayDefault() async throws {
        let defaults = try #require(UserDefaults(suiteName: "TargetModelCatalogTests.\(UUID())"))
        var routed = CodexModelFixtures.wireModel("gemini-4-neon", name: "Gemini 4 Neon", efforts: ["low", "medium", "high"])
        routed["agentProvider"] = "claude"
        routed["modelProvider"] = "router"
        routed["modelProviderName"] = "Router"
        var neon = CodexModelFixtures.wireModel("antigravity/gemini-4-neon", name: "Gemini 4 Neon", efforts: ["low", "medium", "high"])
        neon["agentProvider"] = "antigravity"
        var argon = CodexModelFixtures.wireModel("antigravity/gemini-4-argon", name: "Gemini 4 Argon", efforts: [])
        argon["agentProvider"] = "antigravity"
        argon["isDefault"] = true
        argon["defaultReasoningEffort"] = NSNull()
        let models = try CodexModelFixtures.models(CodexModelFixtures.wireModels() + [routed, neon, argon])
        let service = CodexModelCatalogService(directory: .temporaryDirectory.appending(path: UUID().uuidString)) { _ in
            CodexAppServerV2.ModelListResponse(data: models, nextCursor: nil)
        }
        await service.refresh()
        let preferences = ModelPickerPreferences(defaults: defaults)
        let catalog = TargetModelCatalog(service: service, preferences: preferences, defaults: defaults)
        #expect(catalog.options(for: .antigravity).map(\.pickerTitle) == ["Gemini 4 Neon", "Gemini 4 Argon"])
        #expect(catalog.options(for: .claude).filter { $0.id == "gemini-4-neon" }.map(\.pickerTitle) == ["Gemini 4 Neon · Router"])
        #expect(catalog.options(for: .codex).allSatisfy { $0.provider == .codex })
        #expect(catalog.provider(forModelID: "antigravity/gemini-4-neon") == .antigravity)
        #expect(catalog.provider(forModelID: "gemini-4-neon") == .claude)
        let reopenedNeon = catalog.option(id: "antigravity/gemini-4-neon", threadID: "antigravity_existing",
                                          modelProvider: ThreadModelProvider("antigravity", threadID: "antigravity_existing"),
                                          effort: nil, reportedSpeed: nil)
        #expect(reopenedNeon?.isListed == true)
        #expect(reopenedNeon?.provider == .antigravity)
        let reopenedRoute = catalog.option(id: "gemini-4-neon", threadID: "claude_existing",
                                           modelProvider: ThreadModelProvider("router", threadID: "claude_existing"),
                                           effort: nil, reportedSpeed: nil)
        #expect(reopenedRoute?.isListed == true)
        #expect(reopenedRoute?.pickerTitle == "Gemini 4 Neon · Router")
        let entry = try #require(service.catalog?.entry(for: "antigravity/gemini-4-neon"))
        let defaultModel = catalog.newChatDefault(for: .antigravity, health: nil).model
        #expect(defaultModel?.id == "antigravity/gemini-4-argon")
        #expect(defaultModel?.reasoningEfforts.isEmpty == true)
        preferences.setModelVisible(false, for: entry)
        #expect(catalog.options(for: .antigravity).map(\.id) == ["antigravity/gemini-4-argon"])
        let retired = catalog.option(id: "router/google/gemini-3.8-flash", threadID: "claude_existing",
                                     modelProvider: .external(id: "router"), effort: nil, reportedSpeed: nil)
        #expect(retired?.isMissingClaudeGemini == true)
        #expect(reopenedRoute?.isMissingClaudeGemini == false)
    }

    @Test func hostClaudeFamiliesReplaceFallbackAndKeepAliasVisibility() async throws {
        let defaults = try #require(UserDefaults(suiteName: "TargetModelCatalogTests.\(UUID())"))
        var mythos = CodexModelFixtures.wireModel("mythos", name: "Claude Mythos", efforts: ["low", "high"])
        mythos["agentProvider"] = "claude"
        var external = CodexModelFixtures.wireModel("relay/other", name: "Other", efforts: ["high"])
        external["agentProvider"] = "claude"
        external["modelProvider"] = "relay"
        external["modelProviderName"] = "Relay"
        let models = try CodexModelFixtures.models(CodexModelFixtures.wireModels() + [mythos, external])
        let service = CodexModelCatalogService(directory: .temporaryDirectory.appending(path: UUID().uuidString)) { _ in
            CodexAppServerV2.ModelListResponse(data: models, nextCursor: nil)
        }
        await service.refresh()
        let preferences = ModelPickerPreferences(defaults: defaults)
        let catalog = TargetModelCatalog(service: service, preferences: preferences, defaults: defaults)
        NewChatDefaults.recordModelSelection("claude-mythos-5-2", defaults: defaults)
        #expect(catalog.options(for: .claude).map(\.id) == ["mythos", "relay/other"])
        #expect(catalog.newChatDefault(for: nil, health: nil).model?.id == "mythos")
        #expect(catalog.provider(forModelID: "claude-mythos-5-2") == .claude)
        #expect(catalog.configured(id: "claude-mythos-5-2").model?.id == "mythos")
        preferences.setClaudeModelVisible(false, id: "mythos")
        #expect(catalog.options(for: .claude).map(\.id) == ["relay/other"])
        #expect(catalog.option(id: "mythos", threadID: "claude_existing", modelProvider: nil, effort: nil, reportedSpeed: nil)?.isListed == true)
    }

    @Test func anExistingConversationOffersOnlyModelsOfItsModelProvider() async throws {
        let defaults = try #require(UserDefaults(suiteName: "TargetModelCatalogTests.\(UUID())"))
        var relay = CodexModelFixtures.wireModel("relay/model-a", name: "Model A", efforts: ["low", "medium", "high"])
        relay["modelProvider"] = "relay"
        relay["modelProviderName"] = "Relay"
        let models = try CodexModelFixtures.models(CodexModelFixtures.wireModels() + [relay])
        let service = CodexModelCatalogService(directory: .temporaryDirectory.appending(path: UUID().uuidString)) { _ in
            CodexAppServerV2.ModelListResponse(data: models, nextCursor: nil)
        }
        await service.refresh()
        let catalog = TargetModelCatalog(service: service, preferences: ModelPickerPreferences(defaults: defaults), defaults: defaults)
        let external = try #require(catalog.option(id: "relay/model-a", threadID: "t", modelProvider: nil, effort: nil, reportedSpeed: nil))
        let native = try #require(catalog.option(id: CodexModelFixtures.solID, threadID: "t", modelProvider: nil, effort: nil, reportedSpeed: nil))

        #expect(external.pickerTitle == "Model A · Relay")
        #expect(native.pickerTitle == "GPT-6.1 Sol")
        #expect(catalog.options(for: .codex).contains(external), "new chats offer every provider")
        #expect(catalog.pickerOptions(including: external, threadModelProvider: nil).map(\.id) == ["relay/model-a"])
        #expect(!catalog.pickerOptions(including: native, threadModelProvider: nil).contains { $0.modelProvider != nil })
        #expect(catalog.pickerOptions(including: native, threadModelProvider: .external(id: "relay")).map(\.id)
            == ["relay/model-a", CodexModelFixtures.solID], "a thread started natively but running on Relay offers Relay's models")

        let encoded = try JSONEncoder().encode(models.last)
        #expect(try JSONDecoder().decode(CodexAppServerV2.Model.self, from: encoded).modelProvider == external.modelProvider)
    }

    @Test func anUnlistedModelOnAnExternalRouteGetsAReadableNameAndItsProvider() throws {
        let defaults = try #require(UserDefaults(suiteName: "TargetModelCatalogTests.\(UUID())"))
        let service = CodexModelCatalogService(directory: .temporaryDirectory) { _ in throw URLError(.notConnectedToInternet) }
        let catalog = TargetModelCatalog(service: service, preferences: ModelPickerPreferences(defaults: defaults), defaults: defaults)
        let external = try #require(catalog.option(id: "copilot/gemini-4-argon", threadID: "t",
            modelProvider: .external(id: "copilot"), effort: "high", reportedSpeed: nil))
        let native = try #require(catalog.option(id: "copilot/gemini-4-argon", threadID: "t",
            modelProvider: .native, effort: nil, reportedSpeed: nil))

        #expect(external.pickerTitle == "Gemini 4 Argon · Copilot")
        #expect(external.reasoningEfforts == [.high])
        #expect(catalog.pickerOptions(including: external, threadModelProvider: .external(id: "copilot")).map(\.id)
            == ["copilot/gemini-4-argon"])
        #expect(native.pickerTitle == "copilot/gemini-4-argon")
        #expect(native.modelProvider == nil)
    }

    @Test func gatewayModelsKeepTheirHarnessAcrossDefaultsAndExistingThreads() async throws {
        let defaults = try #require(UserDefaults(suiteName: "TargetModelCatalogTests.\(UUID())"))
        var external = CodexModelFixtures.wireModel("relay/model-a", name: "Model A", efforts: ["low", "medium", "high"], inputModalities: ["text"])
        external["modelProvider"] = "relay"
        external["modelProviderName"] = "Relay"
        external["agentProvider"] = "claude"
        let models = try CodexModelFixtures.models(CodexModelFixtures.wireModels() + [external])
        let service = CodexModelCatalogService(directory: .temporaryDirectory.appending(path: UUID().uuidString)) { _ in
            CodexAppServerV2.ModelListResponse(data: models, nextCursor: nil)
        }
        await service.refresh()
        let preferences = ModelPickerPreferences(defaults: defaults)
        let catalog = TargetModelCatalog(service: service, preferences: preferences, defaults: defaults)
        NewChatDefaults.recordModelSelection("relay/model-a", defaults: defaults)

        let selected = try #require(catalog.newChatDefault(for: nil, health: nil).model)
        #expect(selected.provider == .claude)
        #expect(selected.modelProvider?.id == "relay")
        #expect(selected.reasoningEfforts == [.low, .medium, .high])
        #expect(!selected.acceptsImages)
        #expect(catalog.configured(id: selected.id).model == selected)
        let nativeClaudeUnavailable = ProviderHealth([.claude: .unavailable(reason: "Native sign-in needed")])
        #expect(catalog.newChatDefault(for: nil, health: nativeClaudeUnavailable).model == selected)
        #expect(!nativeClaudeUnavailable.isImpaired(selected))
        #expect(catalog.options(for: .claude).contains(selected))
        #expect(!catalog.options(for: .codex).contains(selected))
        #expect(catalog.pickerOptions(including: selected, threadModelProvider: .external(id: "relay")) == [selected])

        let existing = try #require(catalog.option(id: selected.id, threadID: "codex-existing", modelProvider: .external(id: "relay"), effort: "high", reportedSpeed: .fast))
        #expect(existing.provider == .codex)
        #expect(existing.isListed)
        #expect(existing.pickerTitle == "Model A · Relay")
        #expect(existing.reasoningEfforts == [.low, .medium, .high])
        #expect(!existing.supportsFastMode)
        #expect(!existing.acceptsImages)
        let wrongRoute = try #require(catalog.option(id: selected.id, threadID: "codex-existing", modelProvider: .external(id: "other"), effort: "high", reportedSpeed: nil))
        #expect(!wrongRoute.isListed)
        #expect(wrongRoute.modelProvider?.id == "other")
        let native = try #require(catalog.option(id: CodexModelFixtures.solID, threadID: "claude_existing", modelProvider: .native, effort: nil, reportedSpeed: nil))
        #expect(!native.isListed)
        #expect(native.provider == .claude)
        let restored = try #require(catalog.option(id: selected.id, threadID: "claude_existing", modelProvider: .external(id: "relay"), effort: nil, reportedSpeed: nil))
        #expect(restored == selected)
        let unknown = try #require(catalog.option(id: "relay/removed", threadID: "claude_existing", modelProvider: .external(id: "relay"), effort: "high", reportedSpeed: nil))
        #expect(unknown.provider == .claude)
        #expect(unknown.modelProvider?.id == "relay")
        #expect(catalog.pickerOptions(including: unknown, threadModelProvider: .external(id: "relay")).map(\.id) == [selected.id, unknown.id])
        #expect(try JSONDecoder().decode(CodexAppServerV2.Model.self, from: JSONEncoder().encode(models.last)).agentProvider == .claude)
        #expect(models.first?.agentProvider == .codex)

        preferences.setModelVisible(false, for: try #require(service.catalog?.entry(for: selected.id)))
        #expect(!catalog.options(for: .claude).contains(selected))
        #expect(catalog.newChatDefault(for: nil, health: nil).model?.id == ClaudeModelCatalog.fableModelID)
    }

    @Test func hiddenClaudeModelsLeavePickersAndDefaultsButKeepTheirIdentity() throws {
        let defaults = try #require(UserDefaults(suiteName: "TargetModelCatalogTests.\(UUID())"))
        let preferences = ModelPickerPreferences(defaults: defaults)
        let catalog = TargetModelCatalog(service: CodexModelCatalogService(directory: .temporaryDirectory) { _ in throw URLError(.notConnectedToInternet) }, preferences: preferences, defaults: defaults)
        let opus = try #require(ClaudeModelCatalog.model(for: "opus"))
        NewChatDefaults.recordModelSelection("claude-opus-5", defaults: defaults)
        #expect(catalog.newChatDefault(for: nil, health: nil).model == opus)

        preferences.setClaudeModelVisible(false, id: opus.id)
        #expect(catalog.options(for: .claude).map(\.id) == ["fable", "sonnet", "haiku"])
        #expect(catalog.newChatDefault(for: nil, health: nil).model?.id == "fable")
        #expect(catalog.configured(id: "claude-opus-5").model == opus)
        #expect(catalog.option(id: "claude-opus-5", threadID: "claude_existing", modelProvider: nil, effort: nil, reportedSpeed: nil) == opus)
        #expect(catalog.pickerOptions(including: opus, threadModelProvider: nil).map(\.id) == ["fable", "sonnet", "haiku", "opus"])

        preferences.setClaudeModelVisible(false, id: "fable")
        #expect(catalog.defaultModel(for: .claude)?.id == "sonnet")
        preferences.setClaudeModelVisible(false, id: "sonnet")
        #expect(catalog.defaultModel(for: .claude)?.id == "haiku")
        preferences.setClaudeModelVisible(false, id: "claude-haiku-5-5")
        #expect(catalog.options(for: .claude).isEmpty)
        #expect(catalog.defaultModel(for: .claude) == nil)
        #expect(catalog.newChatDefault(for: nil, health: nil) == .notOffered)
        #expect(catalog.newChatUnavailableReason(for: nil).contains("Claude Code"))
        #expect(catalog.configured(id: "opus").model == opus)
        #expect(NewChatDefaults.preferredModelID(defaults: defaults) == "claude-opus-5")

        preferences.setClaudeModelVisible(true, id: "opus")
        #expect(catalog.newChatDefault(for: nil, health: nil).model == opus)
    }

    @Test func aNewChatStartsOnAWorkingProviderWhileTheDefaultOneIsUnavailable() async throws {
        let defaults = try #require(UserDefaults(suiteName: "TargetModelCatalogTests.\(UUID())"))
        let models = try CodexModelFixtures.models()
        let service = CodexModelCatalogService(directory: .temporaryDirectory.appending(path: UUID().uuidString)) { _ in
            CodexAppServerV2.ModelListResponse(data: models, nextCursor: nil)
        }
        await service.refresh()
        let catalog = TargetModelCatalog(service: service, preferences: ModelPickerPreferences(defaults: defaults), defaults: defaults)
        let codexDown = ProviderHealth([.codex: .unavailable(reason: "Codex sign-in needed"), .claude: .ready])
        let bothDown = ProviderHealth([.codex: .unavailable(reason: "Codex sign-in needed"), .claude: .unavailable(reason: "Claude signed out")])
        let fallback = ProviderHealth([.codex: .fallback(route: "copilot", reason: "Codex subscription sign-in failed")])

        #expect(catalog.newChatDefault(for: nil, health: nil).model?.provider == .codex)
        #expect(catalog.newChatDefault(for: nil, health: codexDown).model?.provider == .claude)
        #expect(catalog.newChatDefault(for: nil, health: fallback).model?.provider == .codex)
        #expect(catalog.newChatDefault(for: nil, health: bothDown).model?.provider == .codex)
        #expect(catalog.newChatDefault(for: .codex, health: codexDown).model?.provider == .codex, "an explicit provider stays")

        NewChatDefaults.recordModelSelection("opus", defaults: defaults)
        let claudeDown = ProviderHealth([.claude: .unavailable(reason: "Claude signed out")])
        #expect(catalog.newChatDefault(for: nil, health: claudeDown).model?.provider == .codex)
        NewChatDefaults.recordModelSelection(CodexModelFixtures.solID, defaults: defaults)
        for id in ["fable", "opus", "sonnet", "haiku"] { catalog.preferences.setClaudeModelVisible(false, id: id) }
        #expect(catalog.newChatDefault(for: nil, health: codexDown).model?.provider == .codex, "no working model keeps the default")
    }
}
