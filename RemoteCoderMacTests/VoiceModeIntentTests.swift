import Foundation
import Observation
import Testing
@testable import RemoteCoder

@MainActor
struct VoiceModeIntentTests {
    @Test func coldVoicePreparationAwaitsTheCachedModel() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        try fixture.selectColdHost(lastKnownHomePath: "/workspace/home")
        let selected = try #require(fixture.workspace.selectedScreen)
        #expect(selected.target.codexModels.catalog == nil)
        let configuration = RemoteCoderVoiceConfiguration(
            modelID: CodexModelFixtures.astraID, reasoningSelectionID: "effort-xhigh", fastModeEnabled: true
        )

        let prepared = try #require(await fixture.workspace.prepareVoiceCall(
            from: selected, startsFreshChat: true, configuration: configuration
        ))

        #expect(prepared === selected)
        #expect(prepared.selectedModel?.id == CodexModelFixtures.astraID)
        #expect(prepared.reasoningSelection == .effort(.xhigh))
        #expect(prepared.fastModeEnabled)
        #expect(prepared.workingDirectory == "/workspace/home")
        #expect(prepared.target.codexModels.hasFetched == false)
    }

    @Test func changingTheDestinationCancelsItsPendingCatalogQuery() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        try fixture.selectColdHost()
        let original = try #require(fixture.workspace.codexModelCatalog.source?.service)
        let next = GatewayHostConfiguration(id: UUID(), name: "Cold destination", hostname: "127.0.0.1", port: 3,
                                            authToken: "fixture-token")
        try CodexModelFixtures.seed(hostID: next.id, storage: fixture.temporaryStorage.storage)
        let switchedWhileUnread = TestFlag()
        withObservationTracking {
            _ = original.catalog
        } onChange: {
            MainActor.assumeIsolated {
                fixture.workspace.settings.upsert(next)
                fixture.workspace.reconcileHosts()
                fixture.workspace.select(hostID: next.id)
                switchedWhileUnread.value = fixture.workspace.codexModelCatalog.source?.service.catalog == nil
            }
        }

        await #expect(throws: CancellationError.self) {
            _ = try await modelIDs(in: fixture.workspace)
        }

        #expect(switchedWhileUnread.value)
        #expect(fixture.workspace.selectedHostID == next.id)
        #expect(try await modelIDs(in: fixture.workspace).contains(CodexModelFixtures.astraID))
    }

    @Test(arguments: [AgentProvider.codex, .claude])
    func catalogChangesKeepAShortcutChosenHiddenModelUntilSettingsHideIt(provider: AgentProvider) async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let catalog = try CodexModelFixtures.catalog()
        let reserve = try #require(catalog.entry(for: CodexModelFixtures.reserveID))
        let option = provider == .codex ? reserve.option : try #require(ClaudeModelCatalog.model(for: "opus"))
        func apply(_ visible: Bool) {
            switch provider {
            case .codex: fixture.workspace.modelPickerPreferences.setModelVisible(visible, for: reserve)
            case .claude, .antigravity: fixture.workspace.modelPickerPreferences.setClaudeModelVisible(visible, id: option.id)
            }
        }
        apply(false)
        let configuration = RemoteCoderVoiceConfiguration(
            modelID: option.id, reasoningSelectionID: "effort-high", fastModeEnabled: true
        )
        try model.prepareForVoiceModePresentation(startsFreshChat: true, configuration: configuration)
        #expect(model.selectedModel == option)

        await model.target.refreshCodexModels()
        #expect(model.selectedModel == option)
        #expect(model.reasoningSelection == .effort(.high))
        #expect(model.fastModeEnabled == option.supportsFastMode)

        fixture.workspace.modelPickerPreferences.setModelVisible(false, for: try #require(catalog.entry(for: CodexModelFixtures.lunaID)))
        #expect(model.selectedModel == option)
        apply(true)
        #expect(model.selectedModel == option)
        apply(false)
        #expect(model.selectedModel?.id == (provider == .codex ? CodexModelFixtures.solID : "fable"))
    }

    @Test func unavailableModelsNameTheirCause() async throws {
        let unloadedFixture = TargetModelFixture()
        defer { await unloadedFixture.cleanUp() }
        let unloadedTarget = unloadedFixture.target
        let unloaded = unloadedTarget.makeScreen(newChat: UUID())
        let message = ChatMessage(role: .user, text: "Keep this conversation")
        unloaded.showPreview([message])
        #expect(unloaded.target.configuredModel(id: CodexModelFixtures.solID) == .listNotLoaded)
        #expect(throws: VoiceModeConfigurationError.modelListNotLoaded) {
            try unloaded.prepareForVoiceModePresentation(startsFreshChat: true, configuration: RemoteCoderVoiceConfiguration(
                modelID: CodexModelFixtures.solID, reasoningSelectionID: nil, fastModeEnabled: false
            ))
        }
        #expect(unloaded.messages.map(\.id) == [message.id])

        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        for entry in try CodexModelFixtures.catalog().entries { fixture.workspace.modelPickerPreferences.setModelVisible(false, for: entry) }
        #expect(throws: VoiceModeConfigurationError.noModelShown) {
            try model.prepareForVoiceModePresentation(startsFreshChat: true, configuration: RemoteCoderVoiceConfiguration(
                modelID: nil, reasoningSelectionID: nil, fastModeEnabled: false
            ))
        }
    }

    @Test func explicitlyUnsupportedEffortFailsInsteadOfSilentlyDowngrading() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let configuration = RemoteCoderVoiceConfiguration(
            modelID: ClaudeModelCatalog.defaultModel.id, reasoningSelectionID: "effort-ultra", fastModeEnabled: false
        )

        #expect(throws: VoiceModeConfigurationError.unsupportedReasoning(
            model: ClaudeModelCatalog.defaultModel.displayName, reasoning: ReasoningEffort.ultra.label
        )) {
            try model.prepareForVoiceModePresentation(startsFreshChat: true, configuration: configuration)
        }
    }

    private func modelIDs(in workspace: ChatWorkspaceModel) async throws -> [String] {
        try await workspace.readNewChatModelCatalog {
            workspace.newChatModelOptions(preferredHostID: workspace.selectedHostID).map(\.id)
        }
    }
}
