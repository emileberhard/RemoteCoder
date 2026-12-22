import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

@Suite(.serialized)
@MainActor
struct ChatSafeAreaTests {
    @Test func theHeaderAndComposerStayInsideTheSafeArea() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosted = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: ChatRootView(workspace: fixture.workspace)
            .environment(fixture.workspace.settings)
            .environment(fixture.workspace.modelPickerPreferences)
            .environment(AppThemeStore())
            .environment(\.scenePhase, .active)
            .environment(\.horizontalSizeClass, .compact))
        hosted.show(controller)
        defer { controller.view.endEditing(true); hosted.close() }
        try #require(await waitUntil {
            controller.view.layoutIfNeeded()
            return frame(of: "new-chat", in: controller.view) != nil && frame(of: "codex-composer-input", in: controller.view) != nil
        })
        let window = try #require(controller.view.window)
        let insets = window.safeAreaInsets
        try #require(insets.top > 0 && insets.bottom > 0)
        #expect(controller.view.safeAreaInsets == insets)
        let header = try #require(frame(of: "new-chat", in: controller.view))
        let composer = try #require(frame(of: "codex-composer-input", in: controller.view))
        #expect(header.minY >= insets.top)
        #expect(composer.minY > header.maxY)
        #expect(composer.maxY <= window.bounds.maxY - insets.bottom + ComposerMetrics.restingSafeAreaOverlap)
    }

    private func frame(of identifier: String, in view: UIView) -> CGRect? {
        if view.accessibilityIdentifier == identifier { return view.convert(view.bounds, to: nil) }
        return view.subviews.lazy.compactMap { frame(of: identifier, in: $0) }.first
    }
}
