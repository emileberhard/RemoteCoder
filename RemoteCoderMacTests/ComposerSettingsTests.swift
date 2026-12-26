import AppKit
import SwiftUI
import Testing
@testable import RemoteCoder

@MainActor
struct ComposerSettingsTests {
    @Test(arguments: [CGFloat(1), CGFloat(2)])
    func loadingAndEmptyDraftKeepTheSameWritingArea(scale: CGFloat) {
        let proposal = CGSize(width: 350, height: 480)
        func size(_ document: ComposerDocument?) -> CGSize {
            let input = WritingAreaFixture(document: document)
                .environment(AppThemeStore())
                .environment(\.interfaceScale, scale)
            return NSHostingController(rootView: input).sizeThatFits(in: proposal)
        }

        let loading = size(nil)
        let empty = size(ComposerDocument(content: .init(runs: []), onChange: {}))
        #expect(loading == empty)
        #expect(loading.width == proposal.width)
        #expect(loading.height > 0)
    }

    @Test func controlsWrapAtHighZoomWithoutMovingWhenActionsAppear() {
        func height(width: CGFloat, actionsWidth: CGFloat) -> CGFloat {
            let controls = ComposerControlLayout(target: ControlMetrics.minimumTarget * 2) {
                Color.clear.frame(width: 320, height: 56)
                Color.clear.frame(width: actionsWidth, height: 56)
            }
            return NSHostingController(rootView: controls).sizeThatFits(in: CGSize(width: width, height: 480)).height
        }

        let narrow = height(width: 480, actionsWidth: 112)
        #expect(narrow == height(width: 480, actionsWidth: 300))
        let wide = height(width: 740, actionsWidth: 300)
        #expect(wide == height(width: 740, actionsWidth: 112))
        #expect(narrow > wide)
        #expect(height(width: 650, actionsWidth: 112) == wide)
        #expect(height(width: 740, actionsWidth: 450) == narrow)
    }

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

private struct WritingAreaFixture: View {
    let document: ComposerDocument?
    @FocusState private var focus: Bool

    var body: some View {
        ComposerTextInput(document: document, prompt: "Message…", focus: $focus,
            actions: ComposerInputActions(send: {}, lastSentPrompt: { nil }, stop: { false },
                attach: { _ in }, openPastedText: { _ in }, dropTargetChanged: { _ in }),
            maximumLines: 8)
    }
}
