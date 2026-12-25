import AppIntents
import Foundation
import Testing
@testable import RemoteCoder

@MainActor
struct VoiceModeIntentTests {
    @Test func callRequestsOtherThanOneModelByAudioAreRejected() throws {
        let intent = RemoteCoderVoiceChatIntent()
        let opus = CodexModelEntity(option: ClaudeModelCatalog.defaultModel)
        intent.destination = .group([opus, opus])
        #expect(throws: VoiceModeConfigurationError.groupCall) { try intent.voiceConfiguration }

        intent.destination = .group([opus])
        #expect(try intent.voiceConfiguration.modelID == opus.id)

        intent.audioVisualMode = .video
        #expect(throws: VoiceModeConfigurationError.videoCall) { try intent.voiceConfiguration }
    }

    @Test func modelPickerListsTheVisibleCatalogOfTheNewChatDestination() async throws {
        let fixture = await WorkspaceFixture()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        try fixture.selectColdHost()
        #expect(fixture.workspace.codexModelCatalog.source?.service.catalog == nil)
        #expect(try await CodexModelQuery.entities(in: fixture.workspace).map(\.id) == [
            CodexModelEntity.appDefaultID, CodexModelFixtures.astraID, CodexModelFixtures.solID,
            CodexModelFixtures.lunaID, CodexModelFixtures.sparkID, "fable", "opus", "sonnet", "haiku",
        ])
    }

    @Test(arguments: [CodexModelEntity.appDefaultID, CodexModelFixtures.astraID])
    func coldIntentOptionsResolveTheCachedModel(modelID: String) async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        try fixture.selectColdHost()
        #expect(fixture.workspace.codexModelCatalog.source?.service.catalog == nil)
        let entity = CodexModelEntity.resolving(modelID, in: fixture.workspace)

        let model = try await CodexIntentModelCatalog.resolve(entity, in: fixture.workspace)

        #expect(model.id == (modelID == CodexModelEntity.appDefaultID ? CodexModelFixtures.solID : modelID))
        #expect(model.supportsFastMode)
        #expect(!fixture.workspace.modelPickerPreferences.reasoningEfforts(for: model).isEmpty)
        #expect(fixture.workspace.codexModelCatalog.source?.service.hasFetched == false)
    }

    @Test(arguments: [
        (CodexModelFixtures.astraID, "on", ConversationSpeed.fast), (CodexModelFixtures.sparkID, "on", .fast), ("fable", "on", .fast),
        (CodexModelFixtures.solID, "off", .standard), (CodexModelFixtures.solID, "ultrafast", .ultrafast),
    ])
    func chosenModelEffortAndSpeedReachTheCall(modelID: String, savedSpeed: String, speed: ConversationSpeed) async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let option = try #require(fixture.workspace.configuredModel(id: modelID).model)
        let intent = RemoteCoderVoiceChatIntent()
        intent.destination = .model(CodexModelEntity.resolving(modelID, in: fixture.workspace))
        intent.reasoning = .xhigh
        let fastMode: CodexIntentFastMode = try #require(CodexIntentFastMode.allCases.first { $0.rawValue == savedSpeed })
        intent.fastMode = fastMode

        #expect(try intent.voiceConfiguration
            == RemoteCoderVoiceConfiguration(modelID: modelID, reasoningSelectionID: "effort-xhigh",
                                            fastModeEnabled: speed.isAccelerated, speed: speed == .ultrafast ? "ultrafast" : nil))
        try model.prepareForVoiceModePresentation(startsFreshChat: true, configuration: try intent.voiceConfiguration)

        #expect(model.selectedModel == option)
        #expect(model.reasoningSelection == .effort(.xhigh))
        #expect(model.fastModeEnabled == (speed.isAccelerated && option.supportsFastMode))
        if option.supportsSpeed(speed) { #expect(model.speedSelection == speed) }
    }

    @Test func unconfiguredShortcutDefersAppDefaultsToTheApp() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let intent = RemoteCoderVoiceChatIntent()
        intent.destination = .model(CodexModelEntity.appDefault(in: fixture.workspace))
        #expect(try intent.voiceConfiguration
            == RemoteCoderVoiceConfiguration(modelID: nil, reasoningSelectionID: nil, fastModeEnabled: NewChatDefaults.speed().isAccelerated))

        try model.prepareForVoiceModePresentation(startsFreshChat: true, configuration: try intent.voiceConfiguration)

        let expected = try #require(fixture.workspace.newChatDefaultModel().model)
        let reasoning = fixture.workspace.modelPickerPreferences.clamped(NewChatDefaults.reasoningSelection(), for: expected)
        #expect(expected.id == CodexModelFixtures.solID)
        #expect(model.selectedModel == expected)
        #expect(model.reasoningSelection == reasoning)
        #expect(model.fastModeEnabled == (NewChatDefaults.speed().isAccelerated && expected.supportsFastMode))
    }

    @Test func hiddenModelsStillRunWhileMissingModelsFail() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let entities = [CodexModelFixtures.reserveID, "gpt-retired"].map { CodexModelEntity.resolving($0, in: fixture.workspace) }
        #expect(entities.map(\.id) == [CodexModelFixtures.reserveID, "gpt-retired"])
        #expect(entities.map(\.name) == ["GPT-Reserve", "gpt-retired"])
        let intent = RemoteCoderVoiceChatIntent()
        intent.destination = .model(entities[0])
        intent.reasoning = .high
        intent.fastMode = .off
        try model.prepareForVoiceModePresentation(startsFreshChat: true, configuration: try intent.voiceConfiguration)
        #expect(model.selectedModel?.id == CodexModelFixtures.reserveID)

        intent.destination = .model(entities[1])
        #expect(throws: VoiceModeConfigurationError.modelNotOffered("gpt-retired")) {
            try model.prepareForVoiceModePresentation(startsFreshChat: true, configuration: try intent.voiceConfiguration)
        }
    }

    @Test func staleClaudePreferenceCannotBlockHostModels() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        await fixture.workspace.retireEverything()
        fixture.defaults.set(["claude": "unavailable-account"], forKey: "accounts.selected-by-provider.v1")
        fixture.defaults.set(ClaudeModelCatalog.fableModelID, forKey: NewChatDefaults.modelDefaultKey)
        let defaults = fixture.defaults
        let storage = fixture.temporaryStorage.storage
        let workspace = ChatWorkspaceModel(settings: fixture.workspace.settings, defaults: defaults,
            makeModel: { ChatTargetModel(host: $0, chatDefaults: defaults, modelPickerPreferences: $1, syncedPreferences: $2, voiceCalls: TestVoiceCalls.center, backgroundExecution: StubBackgroundExecution(), uploadContinuation: ForegroundUploadContinuation(), gatewayPolicy: .production, storage: storage, htmlVisuals: HTMLVisualServices(directory: storage.root.appending(path: "html-visuals")), dictationVoices: $3) },
            voiceCalls: TestVoiceCalls.center, makeBackgroundExecution: { StubBackgroundExecution() }, uploadContinuation: ForegroundUploadContinuation(), gatewayPolicy: .production, storage: storage)

        await workspace.finishHostChanges()
        for target in workspace.models { await target.restoreCachedCodexModels() }
        #expect(workspace.configuredModel(id: ClaudeModelCatalog.opusModelID).model?.id == ClaudeModelCatalog.opusModelID)
        #expect(try await CodexIntentModelCatalog.resolve(nil, in: workspace).id == ClaudeModelCatalog.fableModelID)
        #expect(workspace.configuredModel(id: CodexModelFixtures.solID).model?.id == CodexModelFixtures.solID)
        await workspace.retireEverything()
    }
}
