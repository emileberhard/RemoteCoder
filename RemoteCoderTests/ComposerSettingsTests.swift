import Foundation
import Testing
@testable import RemoteCoder

@MainActor
struct ComposerSettingsTests {
    @Test func testOpeningVoiceFromComposerPreservesTheVisibleConversation() async throws {
        let original = ChatMessage(
            role: .user,
            text: "Remember the garden and library discussion"
        )
        let fixture = await WorkspaceFixture()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        await model.target.restoreCachedCodexModels()
        model.showPreview([original])
        _ = try #require(model.selectedModel)

        model.selectReasoning(.effort(.xhigh), for: nil)
        try model.prepareForVoiceModePresentation(startsFreshChat: false)

        #expect(model.messages.map(\.id) == [original.id])
        #expect(model.messages.map(\.text) == [original.text])
        #expect(model.reasoningSelection == .effort(.xhigh))
    }

    @Test func testVoiceIntentStartsAFreshChatOnTheNewChatDefaultModel() async throws {
        let fixture = await WorkspaceFixture()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        fixture.defaults.set(CodexModelFixtures.sparkID, forKey: NewChatDefaults.modelDefaultKey)
        fixture.defaults.set("effort-low", forKey: NewChatDefaults.reasoningDefaultKey)
        NewChatDefaults.setFastModeEnabled(true, defaults: fixture.defaults)
        let model = try #require(fixture.workspace.selectedScreen)
        await model.target.restoreCachedCodexModels()
        model.startNewConversation()
        model.showPreview([
            ChatMessage(role: .user, text: "old context"),
        ])

        try model.prepareForVoiceModePresentation(startsFreshChat: true)

        #expect(model.messages.isEmpty)
        #expect(model.selectedModel?.id == CodexModelFixtures.sparkID)
        #expect(model.reasoningSelection == .effort(.low))
        #expect(!model.fastModeEnabled)
    }

    @Test func existingVoiceConversationKeepsItsProjectDirectory() async {
        let fixture = TargetModelFixture()
        defer { await fixture.cleanUp() }
        let target = fixture.target
        await target.restoreCachedCodexModels()
        let model = target.makeScreen(newChat: UUID())
        model.updateWorkingDirectory("/Users/developer/RemoteCoder")
        await model.prepareVoiceModeWorkingDirectory(startsFreshChat: false)
        #expect(model.workingDirectory == "/Users/developer/RemoteCoder")
    }

    @Test func shortcutConfigurationAppliesWithoutChangingNewChatDefaults() async throws {
        let fixture = TargetModelFixture()
        defer { await fixture.cleanUp() }
        let temporary = fixture.temporaryStorage
        let target = fixture.target
        await target.restoreCachedCodexModels()
        let model = target.makeScreen(newChat: UUID())
        let defaultModel = model.target.newChatDefaultModel().model
        let preferredModelID = NewChatDefaults.preferredModelID(defaults: temporary.defaults)
        let defaultReasoning = NewChatDefaults.reasoningSelection(defaults: temporary.defaults)
        let defaultFastMode = NewChatDefaults.fastModeEnabled(defaults: temporary.defaults)
        let configuration = RemoteCoderVoiceConfiguration(
            modelID: ClaudeModelCatalog.fableModelID,
            reasoningSelectionID: "effort-xhigh",
            fastModeEnabled: false
        )

        try model.prepareForVoiceModePresentation(startsFreshChat: true, configuration: configuration)

        #expect(model.selectedModel?.id == ClaudeModelCatalog.fableModelID)
        #expect(model.reasoningSelection == .effort(.xhigh))
        #expect(!model.fastModeEnabled)
        #expect(NewChatDefaults.preferredModelID(defaults: temporary.defaults) == preferredModelID)
        #expect(NewChatDefaults.reasoningSelection(defaults: temporary.defaults) == defaultReasoning)
        #expect(NewChatDefaults.fastModeEnabled(defaults: temporary.defaults) == defaultFastMode)

        model.startNewConversation()
        #expect(model.selectedModel == defaultModel)
        #expect(model.reasoningSelection == defaultReasoning)
        #expect(model.fastModeEnabled == (defaultFastMode && defaultModel?.supportsFastMode == true))
    }
}
