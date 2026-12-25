import Foundation
import SwiftUI
import Testing
@testable import RemoteCoder

@MainActor
struct HapticOwnershipTests {
    @Test func changingPresentationOrRetiringDropsDelayedFeedbackAndResetIsSilent() async {
        let haptics = HapticFixture()
        let fixture = TargetModelFixture(haptics: haptics.service)
        defer { await fixture.cleanUp(); haptics.cleanUp() }
        let screen = fixture.target.makeScreen(newChat: UUID())
        screen.setPresentation(TargetPresentation(presented: true))
        let first = fixture.target.feedbackForCurrentConversation()
        first(.commit)
        #expect(haptics.native.events.last == HapticEvent.commit.recipe)
        let before = haptics.native.events
        screen.setPresentation(TargetPresentation(presented: false))
        screen.setPresentation(TargetPresentation(presented: true))
        first(.error)
        #expect(haptics.native.events == before)
        let second = fixture.target.feedbackForCurrentConversation()
        screen.startNewConversation()
        second(.success)
        #expect(haptics.native.events == before)
        let third = fixture.target.feedbackForCurrentConversation()
        fixture.target.beginRetirement()
        third(.success)
        #expect(haptics.native.events == before)
    }

    @Test(arguments: [
        ("completed", .success), ("failed", .error), ("interrupted", nil), ("unknown", nil), ("new-provider-status", nil),
    ] as [(String, HapticEvent?)])
    func terminalFeedbackUsesTheActualResultAndIsNotRepeated(status: String, expected: HapticEvent?) async throws {
        let haptics = HapticFixture()
        let fixture = TargetModelFixture(haptics: haptics.service)
        defer { await fixture.cleanUp(); haptics.cleanUp() }
        let screen = fixture.target.makeScreen(newChat: UUID())
        screen.setPresentation(TargetPresentation(presented: true))
        screen.setActiveSessionID("claude_test")
        let event = try completion(thread: "claude_test", status: status)
        await fixture.target.apply(gatewayEvent: event)
        #expect(haptics.native.events.last == expected?.recipe)
        let before = haptics.native.events
        await fixture.target.apply(gatewayEvent: event)
        #expect(haptics.native.events == before)
        if status == "unknown" {
            await fixture.target.apply(gatewayEvent: try completion(thread: "claude_test", status: "failed"))
            #expect(haptics.native.events.last == HapticEvent.error.recipe)
        }
    }

    @Test func replayAndHiddenHostCompletionRemainSilent() async throws {
        let haptics = HapticFixture()
        let fixture = TargetModelFixture(haptics: haptics.service)
        defer { await fixture.cleanUp(); haptics.cleanUp() }
        let screen = fixture.target.makeScreen(newChat: UUID())
        screen.setActiveSessionID("claude_test")
        await fixture.target.apply(gatewayEvent: try completion(thread: "claude_test", status: "completed"))
        #expect(haptics.native.events.isEmpty)
        screen.setPresentation(TargetPresentation(presented: true))
        await fixture.target.apply(gatewayEvent: try completion(thread: "claude_test", status: "completed", turn: "2"), replay: true)
        #expect(haptics.native.events.isEmpty)
    }

    @Test func attachmentFeedbackCannotFollowADifferentDraft() async throws {
        let haptics = HapticFixture()
        let fixture = TargetModelFixture(haptics: haptics.service)
        defer { await fixture.cleanUp(); haptics.cleanUp() }
        let screen = fixture.target.makeScreen(newChat: UUID())
        screen.setPresentation(TargetPresentation(presented: true))
        #expect(await screen.prepareDraft())
        let draft = try #require(screen.currentDraft)
        let feedback = screen.attachmentFeedback(for: draft)
        screen.startNewConversation()
        feedback(.commit)
        #expect(haptics.native.events.isEmpty)
    }

    @Test func nativeFeedbackOnlyFollowsAcceptedUserChangesAndPreservesTransactions() {
        let fixture = HapticFixture()
        defer { fixture.cleanUp() }
        var value = 0
        var receivedAnimation: Animation?
        let original = Binding(get: { value }, set: { new, transaction in
            if new < 10 { value = new }
            receivedAnimation = transaction.animation
        })
        let input = original.nativeSelectionFeedback(using: fixture.service)
        value = 2 // Programmatic restoration never goes through the input binding.
        #expect(fixture.native.events.isEmpty)
        input.wrappedValue = 2
        #expect(fixture.native.events.isEmpty)
        input.transaction(Transaction(animation: .linear)).wrappedValue = 3
        #expect(receivedAnimation == .linear)
        #expect(fixture.native.events.last == HapticRecipe.selection)
        let accepted = fixture.native.events.count
        input.wrappedValue = 99
        #expect(value == 3)
        #expect(fixture.native.events.count == accepted)
    }

    private func completion(thread: String, status: String, turn: String = "1") throws -> RoutedGatewayEvent {
        try #require(GatewayNotificationRouting.route(GatewayEventFixture.notification(
            method: "turn/completed",
            params: .object(["threadId": .string(thread), "turn": .object(["id": .string(turn), "status": .string(status)])]),
            receivedAt: .now, sequence: nil)))
    }
}
