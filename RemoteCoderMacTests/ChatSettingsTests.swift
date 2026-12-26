import Foundation
import Testing
@testable import RemoteCoder

@MainActor
@Suite(.serialized)
struct ChatSettingsTests {
    @Test(arguments: [(false, .automatic), (true, .effort(.high))] as [(Bool, ReasoningSelection)])
    func activeModelRefreshDropsRemovedDaybreakMetadataAndRestoresReappearance(
        removesModel: Bool, reasoning: ReasoningSelection
    ) async throws {
        let modelID = CodexModelFixtures.solID
        let gateway = try FakeGatewayServer(threadID: "catalog-refresh", model: modelID, modelProvider: "openai")
        await gateway.serveHistory([])
        await gateway.serveThreadSettings(model: modelID, effort: "high")
        let blue = CodexModelFixtures.wireModel(modelID, name: "Selected model", efforts: ["low", "medium", "high"],
            serviceTiers: ["priority"], cyberPrograms: ["daybreakBlue"])
        try await gateway.serveModels(CodexModelFixtures.models([blue]))
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try #require(fixture.workspace.selectedScreen)
        await screen.target.prepareIfNeeded()
        await screen.target.refreshCodexModels()
        var thread = try fixture.thread("catalog-refresh", updatedAt: 100)
        thread.model = modelID
        thread.reasoningEffort = .high
        screen.resumeConversation(thread)
        try #require(await waitUntil { screen.loadingTranscriptID == nil && screen.areConversationSettingsReady })
        screen.restorePicker(from: thread, saved: ConversationMetadata(sessionID: thread.id, modelID: modelID,
            reasoningSelectionID: reasoning.id, fastModeEnabled: true, source: .selection, updatedAt: .now))
        #expect(screen.selectedModel?.supportsDaybreakBlue == true)
        #expect(screen.reasoningSelection == reasoning)
        #expect(screen.speedState == .readback(nil, remembered: .fast))

        let replacement = CodexModelFixtures.wireModel(removesModel ? CodexModelFixtures.astraID : modelID,
            name: "Current discovery", efforts: ["low", "medium", "high"], cyberPrograms: ["standard"])
        try await gateway.serveModels(CodexModelFixtures.models([replacement]))
        await screen.target.refreshCodexModels()

        #expect(screen.target.codexModels.refreshError == nil)
        #expect(screen.selectedModel?.id == modelID)
        #expect(screen.selectedModel?.isListed == !removesModel)
        #expect(screen.selectedModel?.supportsDaybreakBlue == false)
        #expect(screen.reasoningSelection == reasoning)
        #expect(screen.speedState == .readback(nil, remembered: .fast))
        if removesModel {
            #expect(screen.selectedModel?.reasoningEfforts == (reasoning.effort.map { [$0] } ?? []))
        }
        try #require(await screen.prepareDraft())
        screen.input = "Continue after discovery changed"
        #expect(await fixture.workspace.send(from: screen))
        try #require(await waitUntil {
            await gateway.requests("turn/start").count == 1 && screen.currentReplyDelivery == .acknowledged
        })
        let removed = try #require(await gateway.requests("turn/start").first?.objectValue)
        #expect(removed["model"] == .string(modelID))
        #expect(removed["effort"] == reasoning.effort.map { .string($0.rawValue) })
        #expect(removed["cyberAccessProgram"] == nil)
        #expect(removed["serviceTier"] == nil)
        try await gateway.notify("turn/completed", ["threadId": .string(thread.id),
            "turn": .object(["id": .string("turn-1"), "status": .string("completed")])])
        try #require(await waitUntil { !screen.isCurrentConversationBusy })

        try await gateway.serveModels(CodexModelFixtures.models([blue]))
        await screen.target.refreshCodexModels()

        #expect(screen.selectedModel?.id == modelID)
        #expect(screen.selectedModel?.isListed == true)
        #expect(screen.selectedModel?.supportsDaybreakBlue == true)
        #expect(screen.reasoningSelection == reasoning)
        #expect(screen.speedState == .readback(nil, remembered: .fast))
        screen.input = "Continue after the model returned"
        #expect(await fixture.workspace.send(from: screen))
        try #require(await waitUntil { await gateway.requests("turn/start").count == 2 })
        let restored = try #require(await gateway.requests("turn/start").last?.objectValue)
        #expect(restored["model"] == .string(modelID))
        #expect(restored["cyberAccessProgram"] == .string("daybreakBlue"))
        #expect(restored["serviceTier"] == nil)
    }

    @Test(arguments: [nil, ConversationMetadata.Source.selection])
    func switchingFromClaudeRestoresAstraWithoutSavingTheProviderDefault(source: ConversationMetadata.Source?) async throws {
        // Simulates metadata corrupted by the previous provider-switch bug.
        let saved = ConversationMetadata(sessionID: "astra-thread", modelID: CodexModelFixtures.solID,
            reasoningSelectionID: "effort-high", fastModeEnabled: true, source: source,
            updatedAt: Date(timeIntervalSince1970: 200), serverRevision: 1)
        let gateway = try await settingsGateway(threadID: "astra-thread", model: CodexModelFixtures.astraID, effort: "xhigh", saved: saved)
        await gateway.serveThreadTier("priority")
        let fixture = try await connectedFixture(gateway)
        defer { await fixture.cleanUp(); await gateway.stop() }
        let model = try #require(fixture.workspace.selectedScreen)
        let fable = try #require(ClaudeModelCatalog.model(for: "fable"))
        model.selectModel(fable, for: nil)
        model.selectReasoning(.effort(.medium), for: nil)

        model.resumeConversation(try fixture.thread("astra-thread", updatedAt: 100))
        try #require(await waitUntil { model.loadingTranscriptID == nil && model.areConversationSettingsReady })

        #expect(model.selectedModel?.id == CodexModelFixtures.astraID)
        #expect(model.reasoningSelection == .effort(.xhigh))
        #expect(model.fastModeEnabled)
        let store = ConversationMetadataStore(hostID: fixture.mini.id, storage: fixture.temporaryStorage.storage)
        #expect(try await store.load().acknowledged[saved.sessionID] == saved)
        #expect(await gateway.requests("conversation/metadata/update").isEmpty)
        model.startNewConversation()
        #expect(model.selectedModel?.id == "fable")
        #expect(model.reasoningSelection == .effort(.medium))
        #expect(!model.fastModeEnabled)
    }

    @Test func switchingToClaudePreservesTheLastManualFastSelection() async throws {
        let gateway = try await settingsGateway(threadID: "claude_existing", model: "opus", effort: "low",
            saved: ConversationMetadata(sessionID: "claude_existing", modelID: "opus",
                reasoningSelectionID: "effort-low", fastModeEnabled: false, updatedAt: .now, serverRevision: 1))
        let fixture = try await connectedFixture(gateway)
        defer { await fixture.cleanUp(); await gateway.stop() }
        let model = try #require(fixture.workspace.selectedScreen)
        let astra = try CodexModelFixtures.option(CodexModelFixtures.astraID)
        model.selectModel(astra, for: nil)
        model.selectReasoning(.effort(.xhigh), for: nil)
        model.selectSpeed(.fast, for: nil)

        model.resumeConversation(try fixture.thread("claude_existing", updatedAt: 100))
        try #require(await waitUntil { model.loadingTranscriptID == nil && model.areConversationSettingsReady })
        #expect(model.selectedModel?.id == "opus")
        #expect(model.reasoningSelection == .effort(.low))
        #expect(!model.fastModeEnabled)
        model.startNewConversation()
        #expect(model.selectedModel == astra)
        #expect(model.reasoningSelection == .effort(.xhigh))
        #expect(model.fastModeEnabled)
    }

    @Test func configuredIdleClaudeSelectionSurvivesReopeningBeforeItsNextTurn() async throws {
        let gateway = try await settingsGateway(threadID: "claude_waiting", model: "claude-sonnet-5", effort: "low",
            saved: ConversationMetadata(sessionID: "claude_waiting", modelID: "opus", reasoningSelectionID: "effort-xhigh",
                fastModeEnabled: false, source: .selection, updatedAt: Date(timeIntervalSince1970: 200), serverRevision: 1))
        let fixture = try await connectedFixture(gateway)
        defer { await fixture.cleanUp(); await gateway.stop() }
        let model = try #require(fixture.workspace.selectedScreen)
        model.resumeConversation(try fixture.thread("claude_waiting", updatedAt: 100))
        try #require(await waitUntil { model.loadingTranscriptID == nil && model.areConversationSettingsReady })
        #expect(model.selectedModel?.id == "opus")
        #expect(model.reasoningSelection == .effort(.xhigh))
    }

    @Test(arguments: [false, true], [false, true])
    func modelAndReasoningDefaultsAreIndependent(fixedModel: Bool, fixedReasoning: Bool) async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        fixture.defaults.set(fixedModel ? "gpt-6-astra" : NewChatDefaults.lastSelectedValue,
            forKey: NewChatDefaults.modelDefaultKey)
        fixture.defaults.set(fixedReasoning ? "effort-low" : NewChatDefaults.lastSelectedValue,
            forKey: NewChatDefaults.reasoningDefaultKey)
        model.selectModel(try CodexModelFixtures.option(CodexModelFixtures.lunaID), for: nil)
        model.selectReasoning(.effort(.xhigh), for: nil)
        model.startNewConversation()
        #expect(model.selectedModel?.id == (fixedModel ? "gpt-6-astra" : "gpt-5.6-luna"))
        #expect(model.reasoningSelection == (fixedReasoning ? .effort(.low) : .effort(.xhigh)))
        fixture.defaults.set(NewChatDefaults.lastSelectedValue, forKey: NewChatDefaults.modelDefaultKey)
        fixture.defaults.set(NewChatDefaults.lastSelectedValue, forKey: NewChatDefaults.reasoningDefaultKey)
        model.startNewConversation()
        #expect(model.selectedModel?.id == "gpt-5.6-luna")
        #expect(model.reasoningSelection == .effort(.xhigh))
    }

    @Test func aModelChoiceWaitsForConfirmedSettings() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        var thread = try fixture.thread("editing", updatedAt: 100)
        thread.model = CodexModelFixtures.astraID
        let luna = try CodexModelFixtures.option(CodexModelFixtures.lunaID)
        model.resumeConversation(thread)
        model.selectModel(luna, for: thread.id)
        #expect(model.selectedModel?.id == CodexModelFixtures.astraID)
        model.restorePicker(from: thread, saved: nil)
        model.selectModel(luna, for: thread.id)
        #expect(model.selectedModel?.id == CodexModelFixtures.lunaID)
    }

    @Test func unknownConversationSettingsDoNotInheritThePreviousChat() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let thread = try fixture.thread("claude_unknown", updatedAt: 100)
        model.resumeConversation(thread)
        #expect(await waitUntil { model.loadingTranscriptID == nil })
        #expect(!model.areConversationSettingsReady)
        #expect(!model.isLoadingConversationSettings)
        #expect(model.settingsUpdateError(for: thread.id) != nil)
        #expect(await model.prepareDraft())
        model.input = "Do not send with a guessed model"
        #expect(await model.send() == false)
    }

    @Test func hidingBothEndsClampsTheCurrentSelectionAndRememberedModelChoice() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        model.selectReasoning(.effort(.low), for: nil)
        fixture.workspace.modelPickerPreferences.show(only: [.medium, .high])
        #expect(model.reasoningSelection == .effort(.medium))
        model.selectReasoning(.effort(.max), for: nil)
        #expect(model.reasoningSelection == .effort(.medium))
        model.selectModel(try #require(ClaudeModelCatalog.model(for: "fable")), for: nil)
        model.selectReasoning(.effort(.xhigh), for: nil)
        model.selectModel(try CodexModelFixtures.option(CodexModelFixtures.solID), for: nil)
        #expect(model.reasoningSelection == .effort(.medium))

        fixture.defaults.set(CodexModelFixtures.astraID, forKey: NewChatDefaults.modelDefaultKey)
        fixture.defaults.set("effort-ultra", forKey: NewChatDefaults.reasoningDefaultKey)
        model.startNewConversation()
        #expect(model.reasoningSelection == .effort(.high))
        fixture.workspace.modelPickerPreferences.show(only: ReasoningEffort.allCases)
        model.startNewConversation()
        #expect(model.reasoningSelection == .effort(.ultra))
    }

    @Test func liveSettingsUpdateIsConversationScopedAndNeverChangesNewChatDefaults() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let astra = try CodexModelFixtures.option(CodexModelFixtures.astraID)
        model.selectModel(astra, for: nil)
        model.selectReasoning(.effort(.xhigh), for: nil)
        model.setActiveSessionID("selected")
        let event = try #require(GatewayNotificationRouting.route(GatewayEventFixture.notification(
            method: "thread/settings/updated", params: .object([
                "threadId": .string("selected"), "threadSettings": .object([
                    "model": .string("gpt-5.6-luna"), "effort": .string("low"), "serviceTier": .string("priority"),
                ]),
            ]), receivedAt: .now, sequence: nil
        )))
        let revisionBeforeChange = model.settingsSelectionRevision
        await model.target.apply(gatewayEvent: event)
        #expect(model.settingsSelectionRevision != revisionBeforeChange)
        #expect(model.selectedModel?.id == "gpt-5.6-luna")
        #expect(model.reasoningSelection == .effort(.low))
        #expect(model.fastModeEnabled)
        let revisionAfterChange = model.settingsSelectionRevision
        await model.target.apply(gatewayEvent: event)
        #expect(model.settingsSelectionRevision == revisionAfterChange)
        model.startNewConversation()
        #expect(model.selectedModel == astra)
        #expect(model.reasoningSelection == .effort(.xhigh))
        #expect(!model.fastModeEnabled)
        await model.target.apply(gatewayEvent: event, replay: true)
        #expect(model.selectedModel == astra)
    }

    @Test(arguments: [false, true])
    func externalSettingsChangeCannotRestoreStalePreferencesOnReopen(claude: Bool) async throws {
        let threadID = claude ? "claude_11111111-1111-1111-1111-111111111111" : "thread"
        let modelID = claude ? "opus" : CodexModelFixtures.astraID
        let gateway = try FakeGatewayServer(threadID: threadID, model: modelID)
        await gateway.serveHistory([])
        await gateway.serveThreadSettings(model: modelID, effort: claude ? nil : "high")
        var saved = ConversationMetadata(sessionID: threadID, modelID: modelID,
            reasoningSelectionID: claude ? "effort-low" : "automatic", fastModeEnabled: false,
            source: .selection, updatedAt: Date(timeIntervalSince1970: 200), serverRevision: 1)
        let acknowledged = saved
        try await gateway.serveMetadata([saved])
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp(); await gateway.stop() }
        let screen = try #require(fixture.workspace.selectedScreen)
        var header = try ThreadFixture.basic(threadID, updatedAt: 100, fields: ["status": ["type": "notLoaded"]])
        header.model = modelID
        header.reasoningEffort = claude ? nil : .high
        await screen.target.metadataService.sync()
        #expect(await screen.target.metadataService.status.error == nil)
        screen.setActiveSessionID(threadID)
        screen.restorePicker(from: header, saved: saved)
        #expect(screen.reasoningSelection == (claude ? .effort(.low) : .automatic))
        saved.reasoningSelectionID = "effort-high"
        saved.serverRevision = 2
        saved.updatedAt = Date(timeIntervalSince1970: 300)
        try await gateway.serveMetadata([saved])
        let reads = await gateway.requests("conversation/metadata/read").count
        await screen.target.apply(gatewayEvent: try settingsEvent(threadID: threadID,
            model: modelID, effort: "high", tier: nil))
        #expect(screen.reasoningSelection == .effort(.high))
        #expect(await gateway.requests("conversation/metadata/read").count == reads)
        screen.startNewConversation()
        screen.resumeConversation(header)
        #expect(await waitUntil { screen.loadingTranscriptID == nil && !screen.isLoadingConversationSettings })
        #expect(screen.reasoningSelection == .effort(.high))
        #expect(await gateway.requests("conversation/metadata/read").count == reads)
        #expect(await gateway.requests("conversation/metadata/update").isEmpty)
        let store = ConversationMetadataStore(hostID: fixture.mini.id, storage: fixture.temporaryStorage.storage)
        let persisted = try await store.load()
        #expect(persisted.acknowledged[threadID] == acknowledged)
        let observation = try #require(persisted.observed?[threadID])
        #expect(observation.metadata.reasoningSelectionID == "effort-high")
        #expect(observation.acknowledgedRevision == acknowledged.serverRevision)
        await screen.target.metadataService.sync()
        #expect(await gateway.requests("conversation/metadata/read").count == reads + 1)
        let synchronized = try await store.load()
        #expect(synchronized.acknowledged[threadID] == saved)
        #expect(synchronized.observed?[threadID] == nil)
        #expect(await gateway.requests("conversation/metadata/update").isEmpty)
    }

    @Test(arguments: ["opus", NewChatDefaults.lastSelectedValue])
    func fastPreferenceSurvivesUnsupportedModelsAndProviderDefaults(defaultModel: String) async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let astra = try CodexModelFixtures.option(CodexModelFixtures.astraID)
        let spark = try CodexModelFixtures.option(CodexModelFixtures.sparkID)
        model.selectModel(astra, for: nil)
        model.selectSpeed(.fast, for: nil)
        fixture.defaults.set(defaultModel, forKey: NewChatDefaults.modelDefaultKey)
        model.startNewConversation()
        model.selectDefaultModel(for: .codex)
        #expect(model.fastModeEnabled)
        model.selectModel(spark, for: nil)
        #expect(!model.fastModeEnabled)
        #expect(model.serviceTierOverride == .clear)
        model.selectModel(astra, for: nil)
        #expect(model.fastModeEnabled)
        model.selectSpeed(.standard, for: nil)
        model.selectModel(spark, for: nil)
        model.selectModel(astra, for: nil)
        #expect(!model.fastModeEnabled)
        #expect(model.fastModeSelection == false)
    }

    @Test func aMissingConversationFolderDoesNotDisplayThePreviousFolder() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.selectedScreen)
        let first = try fixture.thread("with-folder", updatedAt: 100)
        screen.resumeConversation(first)
        #expect(screen.conversationDirectory == first.cwd)
        screen.resumeConversation(try ThreadFixture.basic("missing-folder", updatedAt: 101, fields: ["cwd": ""]))
        #expect(screen.conversationDirectory == nil)
    }

    @Test func changesAvailabilityFollowsWhatTheSwitchHeaderAllows() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let screen = try #require(fixture.workspace.selectedScreen)
        var thread = try fixture.thread("switched-changes", updatedAt: 100)
        func header(revision: UInt64, actions: Set<ConversationSwitchHeader.Action>) -> ConversationSwitchHeader {
            .init(threadId: thread.id, cwd: thread.cwd, revision: revision,
                selection: .init(provider: .claude, model: "opus", effort: nil, serviceTier: nil, summary: nil),
                observationMode: .gateway, switched: true, actions: actions, active: nil, switchDisabledReason: nil, inputHold: nil)
        }

        screen.resumeConversation(thread)
        #expect(screen.canReviewChanges)
        screen.target.acceptSwitchHeader(header(revision: 1, actions: [.start]), authoritative: true)
        #expect(!screen.canReviewChanges)
        screen.target.acceptSwitchHeader(header(revision: 2, actions: [.start, .changes]), authoritative: true)
        #expect(screen.canReviewChanges)

        screen.startNewConversation()
        #expect(!screen.canReviewChanges)
        thread.switching = header(revision: 3, actions: [.start])
        screen.resumeConversation(thread)
        #expect(!screen.canReviewChanges)
        #expect(screen.target.switchDirectory.replaysFromGatewayHistory(threadID: thread.id))
    }

    @Test func pendingReasoningEditRetainsRememberedFastChoiceAcrossConversationSwitch() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let spark = try CodexModelFixtures.option(CodexModelFixtures.sparkID)
        let astra = try CodexModelFixtures.option(CodexModelFixtures.astraID)
        var thread = try fixture.thread("pending-remembered-fast", updatedAt: 100)
        thread.model = spark.id
        thread.extra = .init(serviceTier: nil)
        let saved = ConversationMetadata(sessionID: thread.id, modelID: spark.id,
            reasoningSelectionID: "automatic", fastModeEnabled: true, source: .selection, updatedAt: .now)
        model.setActiveSessionID(thread.id)
        model.restorePicker(from: thread, saved: saved)
        model.selectReasoning(.effort(.medium), for: thread.id)
        #expect(model.isUpdatingSettings(for: thread.id))
        model.startNewConversation()
        model.resumeConversation(thread)
        #expect(model.fastModeSelection == nil)
        #expect(model.speedState.remembered == .fast)
        #expect(model.restorePendingConversationSettings(for: thread.id))
        #expect(model.fastModeSelection == false)
        #expect(model.speedState.remembered == .fast)
        model.selectModel(astra, for: thread.id)
        #expect(model.fastModeSelection == true)
        #expect(model.serviceTierOverride == .set(.fast))
    }

    @Test func unrelatedSettingsEventDoesNotStrandConversationRestore() async throws {
        let gateway = try await settingsGateway(threadID: "restoring-a", model: CodexModelFixtures.astraID)
        let fixture = try await connectedFixture(gateway)
        defer { await fixture.cleanUp(); await gateway.stop() }
        let model = try #require(fixture.workspace.selectedScreen)
        var thread = try fixture.thread("restoring-a", updatedAt: 100)
        thread.model = CodexModelFixtures.astraID
        thread.extra = .init(serviceTier: nil)
        model.resumeConversation(thread)
        #expect(!model.areConversationSettingsReady)
        #expect(model.selectedModel?.id == thread.model)
        await model.target.apply(gatewayEvent: try settingsEvent(threadID: "unrelated-b",
            model: CodexModelFixtures.solID, effort: "high", tier: "fast"))
        #expect(await waitUntil { model.areConversationSettingsReady })
        #expect(model.selectedModel?.id == thread.model)
    }

    @Test(arguments: [false, true])
    func cacheMissObservationCannotInheritPreviousThreadsRememberedFastChoice(savedFast: Bool) async throws {
        let gateway = try await settingsGateway(threadID: "uncached-a", model: CodexModelFixtures.astraID,
            saved: ConversationMetadata(sessionID: "uncached-a", modelID: CodexModelFixtures.astraID,
                reasoningSelectionID: "automatic", fastModeEnabled: savedFast, source: .selection, updatedAt: .now, serverRevision: 1))
        let fixture = try await connectedFixture(gateway)
        defer { await fixture.cleanUp(); await gateway.stop() }
        let model = try #require(fixture.workspace.selectedScreen)
        let astra = try CodexModelFixtures.option(CodexModelFixtures.astraID)
        model.selectModel(astra, for: nil)
        model.selectSpeed(ConversationSpeed(accelerated: !savedFast), for: nil)
        model.setActiveSessionID("previous-b")
        #expect(model.speedState.remembered == ConversationSpeed(accelerated: !savedFast))
        var thread = try fixture.thread("uncached-a", updatedAt: 100)
        thread.model = astra.id
        model.resumeConversation(thread)
        #expect(!model.areConversationSettingsReady)
        #expect(model.selectedModel?.id == astra.id)
        #expect(model.fastModeSelection == nil)
        #expect(model.speedState.remembered == nil)
        try #require(await waitUntil { model.loadingTranscriptID == nil && model.areConversationSettingsReady })
        #expect(model.fastModeSelection == nil)
        #expect(model.speedState.remembered == ConversationSpeed(accelerated: savedFast))
        await model.target.apply(gatewayEvent: try settingsEvent(threadID: thread.id,
            model: astra.id, effort: "medium", tier: nil))
        #expect(model.areConversationSettingsReady)
        #expect(model.fastModeSelection == false)
        #expect(model.speedState.remembered == ConversationSpeed(accelerated: savedFast))
        model.selectReasoning(.effort(.high), for: thread.id)
        #expect(model.speedState.remembered == ConversationSpeed(accelerated: savedFast))
        #expect(try await ConversationMetadataStore(hostID: fixture.mini.id, storage: fixture.temporaryStorage.storage)
            .load().acknowledged[thread.id]?.fastModeEnabled == savedFast)
    }

    private func settingsGateway(threadID: String, model: String, effort: String? = nil,
                                 saved: ConversationMetadata? = nil) async throws -> FakeGatewayServer {
        let gateway = try FakeGatewayServer(threadID: threadID, model: model, modelProvider: "openai")
        await gateway.serveHistory([])
        await gateway.serveThreadSettings(model: model, effort: effort)
        try await gateway.serveMetadata(saved.map { [$0] } ?? [])
        return gateway
    }

    private func connectedFixture(_ gateway: FakeGatewayServer) async throws -> WorkspaceFixture {
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        await fixture.restoreCachedModels()
        await fixture.workspace.selectedScreen?.target.metadataService.sync()
        return fixture
    }

    private func settingsEvent(threadID: String, model: String, effort: String,
                               tier: String?) throws -> RoutedGatewayEvent {
        try #require(GatewayNotificationRouting.route(GatewayEventFixture.notification(
            method: "thread/settings/updated", params: .object([
                "threadId": .string(threadID), "threadSettings": .object([
                    "model": .string(model), "effort": .string(effort),
                    "serviceTier": tier.map(JSONValue.string) ?? .null,
                ]),
            ]), receivedAt: .now, sequence: nil
        )))
    }

    @Test func drawerForkOmitsTheVisibleConversationsTierForAnotherThread() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        model.selectModel(try CodexModelFixtures.option(CodexModelFixtures.astraID), for: nil)
        model.selectSpeed(.standard, for: nil)
        model.setActiveSessionID("visible")
        #expect(model.forkServiceTier(for: "visible") == .clear)
        #expect(model.forkServiceTier(for: "drawer-thread") == nil)
    }
}
