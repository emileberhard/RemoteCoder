import CoreHaptics
import Foundation
import Testing
import UIKit
@testable import RemoteCoder

@MainActor
struct HapticServiceTests {
    @Test func attachmentSurvivesTemporaryPresenterRemovalUntilDismantled() throws {
        let fixture = HapticFixture()
        defer { fixture.cleanUp() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let first = HapticAttachment.AttachmentView(service: fixture.service)
        window.addSubview(first)
        fixture.service.play(.copied)
        #expect(window.interactions.compactMap { $0 as? UIImpactFeedbackGenerator }.count == 1)
        first.removeFromSuperview()
        fixture.service.play(.selection)
        #expect(window.interactions.compactMap { $0 as? UIFeedbackGenerator }.count == 2)
        window.addSubview(first)
        #expect(window.interactions.compactMap { $0 as? UIFeedbackGenerator }.count == 2)
        let second = HapticAttachment.AttachmentView(service: fixture.service)
        window.addSubview(second)
        #expect(window.interactions.compactMap { $0 as? UIFeedbackGenerator }.isEmpty)
        first.detach()
        first.removeFromSuperview()
        fixture.service.play(.selection)
        #expect(window.interactions.compactMap { $0 as? UISelectionFeedbackGenerator }.count == 1)
        second.removeFromSuperview()
        #expect(window.interactions.compactMap { $0 as? UISelectionFeedbackGenerator }.count == 1)
        second.detach()
        #expect(window.interactions.compactMap { $0 as? UIFeedbackGenerator }.isEmpty)
        fixture.service.play(.selection)
        #expect(window.interactions.compactMap { $0 as? UIFeedbackGenerator }.isEmpty)
    }

    @Test func selectionInteractionsUseOnlyTheirViewAttachedGeneratorAndReleaseIt() throws {
        let fixture = HapticFixture()
        defer { fixture.cleanUp() }
        let owner = UUID()
        let view = UIView()
        fixture.service.beginSelectionInteraction(owner: owner, in: view)
        #expect(fixture.players.isEmpty)
        let generator = try #require(view.interactions.compactMap { $0 as? UISelectionFeedbackGenerator }.first)
        #expect(generator.view === view)
        fixture.service.playInteraction(.selection, owner: owner)
        #expect(fixture.native.events.isEmpty)
        fixture.service.finishInteraction(owner: owner)
        #expect(generator.view == nil)
        #expect(view.interactions.compactMap { $0 as? UISelectionFeedbackGenerator }.isEmpty)
        fixture.service.playInteraction(.selection, owner: owner)
        #expect(fixture.native.events.isEmpty)
    }

    @Test func customAccentsAreShortAndConstructWithoutHardwarePlayback() throws {
        for accent in HapticAccent.allCases {
            let pattern = try accent.makePattern()
            #expect(pattern.duration > 0)
            #expect(pattern.duration <= 0.1)
        }
    }
}
