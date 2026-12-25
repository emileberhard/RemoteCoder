import Foundation
import Testing
@testable import RemoteCoder

@MainActor
struct AccountIsolationTests {
    @Test func oldGatewayEnrollmentsCannotCreateAdditionalContextsOrQuota() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let identity = ProviderAccountIdentity(key: "one-account", email: "person@example.test", workspace: nil)
        func snapshot(_ id: String, isDefault: Bool, percent: Double) -> ProviderAccountSnapshot {
            ProviderAccountSnapshot(id: id, provider: .codex, label: "Main", enabled: true, generation: 1,
                isDefault: isDefault, identity: identity, plan: "pro", state: .ready,
                windows: [.init(id: "weekly", label: "Weekly", durationMinutes: 10080, usedPercent: percent, resetsAt: nil, model: nil)],
                observedAt: 100, stale: false, error: nil, activeTurns: 0, incomingCallRoutingId: nil)
        }
        let current = snapshot("default-codex", isDefault: true, percent: 41)
        let retired = snapshot(UUID().uuidString, isDefault: false, percent: 99)
        try await AccountDirectoryStore(storage: fixture.temporaryStorage.storage).save(
            .init(schemaVersion: 2, accounts: [current, retired], refreshing: false), hostID: fixture.mini.id)
        await fixture.workspace.accountDirectory.restore()
        #expect(fixture.workspace.models.count == fixture.workspace.settings.hosts.count)
        let accounts = fixture.workspace.accountDirectory.codexAccounts
        let group = try #require(accounts.hosted.first)
        #expect(accounts.selected(on: fixture.mini.id)?.id == group.id)
        #expect(group.hosts.count == 1)
        #expect(group.sample.id == "default-codex")
        #expect(group.sample.windows.first?.usedPercent == 41)
    }

    @Test func changingProviderKeepsTheSameDraftAndFastPreference() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        await fixture.restoreCachedModels()
        let workspace = fixture.workspace
        let source = try #require(workspace.selectedScreen)
        #expect(await source.prepareDraft())
        source.selectModel(try CodexModelFixtures.option(CodexModelFixtures.astraID), for: nil)
        source.selectSpeed(.fast, for: nil)
        source.input = "Keep this prompt"
        let attachment = ComposerAttachment.text("Keep this attachment")
        source.composerAttachments = [attachment]
        workspace.selectModel(ClaudeModelCatalog.defaultModel)
        #expect(workspace.selectedScreen === source)
        #expect(source.currentAgentProvider == .claude)
        #expect(source.composerDocument?.content == .init(runs: [.text("Keep this prompt"), .paste(.init(id: attachment.id, text: "Keep this attachment"))]))
        #expect(source.composerAttachments.isEmpty)
        #expect(source.fastModeSelection == true)
        workspace.selectModel(try CodexModelFixtures.option(CodexModelFixtures.astraID))
        #expect(source.fastModeEnabled)
    }
}
