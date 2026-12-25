import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

@Suite(.serialized)
@MainActor
struct ChatWorkspaceStartupTests {
    @Test func mountingTheRootReplacesRetiredAccountSelectionWithItsHost() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        await fixture.workspace.retireEverything()
        let accountID = UUID()
        let account = ProviderAccountSnapshot(
            id: accountID.uuidString, provider: .codex, label: "Saved account",
            enabled: true, generation: 1, isDefault: false,
            identity: .init(key: "saved-account", email: nil, workspace: nil),
            plan: "pro", state: .ready, windows: [], observedAt: 100,
            stale: false, error: nil, activeTurns: 0,
            incomingCallRoutingId: nil
        )
        try await AccountDirectoryStore(storage: fixture.temporaryStorage.storage).save(
            .init(schemaVersion: 2, accounts: [account], refreshing: false),
            hostID: fixture.mini.id
        )
        fixture.defaults.set(
            [fixture.mini.id.uuidString: accountID.uuidString],
            forKey: "accounts.selected-by-host.v1"
        )
        let workspace = try await fixture.relaunch()
        defer { await workspace.retireEverything() }
        #expect(workspace.selectedHost != nil)
        #expect(workspace.keyWindow.selectedTarget == ExecutionTarget(hostID: fixture.mini.id))

        let app = RemoteCoderAppModel(workspace: workspace, voiceCalls: TestVoiceCalls.center, scenes: ScenePhaseAggregate(),
                                      makeBackgroundExecution: { StubBackgroundExecution() })
        app.start()
        defer { app.terminate() }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: ChatRootView(workspace: workspace)
            .environment(workspace.settings)
            .environment(workspace.modelPickerPreferences)
            .environment(AppThemeStore())
            .environment(\.scenePhase, .active))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }

        #expect(await waitUntil { workspace.selectedScreen?.hostID == fixture.mini.id })
        let restored = try #require(workspace.selectedModel)
        #expect(restored.hostID == fixture.mini.id)
        #expect(restored.isVisible)
        #expect(!restored.isRetired)
        #expect(workspace.keyWindow.selectedTarget == ExecutionTarget(hostID: fixture.mini.id))
    }
}
