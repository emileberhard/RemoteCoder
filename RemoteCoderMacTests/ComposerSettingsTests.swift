import Foundation
import Testing
@testable import RemoteCoder

@MainActor
struct ComposerSettingsTests {
    @Test func pendingSettingsAndFailuresStayWithTheirConversation() async throws {
        let fixture = await WorkspaceFixture()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let option = try CodexModelFixtures.option(CodexModelFixtures.lunaID)
        model.applyConversationSettings(ConversationSettingsUpdate(
            threadID: "failed-thread", model: option, reasoning: .effort(.medium),
            speedState: .selection(.standard)
        ))
        #expect(model.isUpdatingSettings(for: "failed-thread"))
        #expect(!model.isUpdatingSettings(for: "other-thread"))
        #expect(!model.isUpdatingSettings(for: nil))
        #expect(await waitUntil { !model.isUpdatingSettings(for: "failed-thread") })
        #expect(model.settingsUpdateError(for: "failed-thread") != nil)
        #expect(model.settingsUpdateError(for: "other-thread") == nil)
        model.startNewConversation()
        #expect(model.settingsUpdateError(for: model.activeSessionID) == nil)
        #expect(model.settingsUpdateError(for: "failed-thread") != nil)
    }
}
