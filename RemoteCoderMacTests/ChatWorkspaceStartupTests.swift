import Foundation
import SwiftData
import Testing
@testable import RemoteCoder

@MainActor
struct ChatWorkspaceStartupTests {
    @Test func keepingTheAppOpenRestartsItsCancelledAccountImport() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        await fixture.workspace.retireEverything()
        let workspace = ChatWorkspaceModel(settings: fixture.workspace.settings, defaults: fixture.defaults,
            voiceCalls: TestVoiceCalls.center, makeBackgroundExecution: { StubBackgroundExecution() }, uploadContinuation: ForegroundUploadContinuation(),
            gatewayPolicy: .production, storage: fixture.temporaryStorage.storage)
        defer { await workspace.retireEverything() }
        workspace.beginTermination()
        #expect(await workspace.flushForTermination().isEmpty)
        #expect(workspace.models.isEmpty)
        workspace.resumeAfterTermination()
        await workspace.finishHostChanges()
        #expect(workspace.selectedScreen?.hostID == fixture.mini.id)
    }

    @Test func anEnrollmentWindowRestoresItsIndependentNewChatSetup() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        await fixture.workspace.retireEverything()
        let host = fixture.mini.id, account = UUID(), slot = UUID()
        for (scope, path, text) in [(StorageScope.host(host), "/repo/A", "Draft A"),
                                   (.account(host: host, account: account), "/repo/B", "Draft B")] {
            let context = try ComposerDraftStore.makeContext(directory: fixture.temporaryStorage.storage.directory(for: scope).appending(path: "drafts"))
            let draft = ComposerDraft(destination: ComposerDraftStore.Destination.newChat(slot).key)
            draft.text = text
            draft.newChat = .init(workingDirectory: path, modelID: CodexModelFixtures.solID, reasoning: .effort(.high), speed: .fast,
                                  forkPoint: nil)
            context.insert(draft)
            try context.save()
        }
        fixture.defaults.set(["host": host.uuidString, "account": account.uuidString, "draft": slot.uuidString], forKey: "workspace.open-conversation.v1")
        let workspace = try await fixture.relaunch()
        let screen = try #require(workspace.selectedScreen)
        await screen.target.restoreCachedCodexModels()
        #expect(await screen.prepareDraft())
        #expect(screen.input == "Draft B")
        #expect(screen.workingDirectory == "/repo/B")
        #expect(screen.newChatDraftID != slot)
        let original = try #require(await screen.target.drafts.draft(for: .newChat(slot)))
        #expect(original.text == "Draft A")
        #expect(original.newChat?.workingDirectory == "/repo/A")
    }
}
