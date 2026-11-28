import SwiftUI
import Testing
import UIKit
@testable import RemoteCoder

@Suite(.serialized)
@MainActor
struct HTMLVisualStreamingBodyTests {
    @Test func legacyEmbedAddsNoStreamingBlockWork() async throws {
        let legacy = ReplyFixture(includeLegacyEmbed: true)
        let plain = ReplyFixture(includeLegacyEmbed: false)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: VStack {
            ReplyView(fixture: legacy)
            ReplyView(fixture: plain)
        }
        .environment(AppThemeStore())
        .environment(\.surfaceVisibility, SurfaceVisibility(SurfaceVisibilityState(isVisible: false))))
        await legacy.rendered.prepare([legacy.message])
        await plain.rendered.prepare([plain.message])
        window.show(controller)
        defer { window.close(); legacy.rendered.retire(); plain.rendered.retire() }
        try await wait(controller) { legacy.counter.counts[1, default: 0] > 0 && plain.counter.counts[1, default: 0] > 0 }

        for suffix in [" one", " two", " three"] {
            let legacyBefore = legacy.counter.counts
            let plainBefore = plain.counter.counts
            let previous = try #require(legacy.rendered[legacy.message.id])
            legacy.message.text += suffix
            plain.message.text += suffix
            await legacy.rendered.prepare([legacy.message])
            await plain.rendered.prepare([plain.message])
            let current = try #require(legacy.rendered[legacy.message.id])
            let control = try #require(plain.rendered[plain.message.id])
            try #require(current.blocks.count == 2)
            #expect(current.blocks[0] == previous.blocks[0])
            #expect(current.plainText == control.plainText)
            try await wait(controller) {
                legacy.counter.counts[1, default: 0] > legacyBefore[1, default: 0] &&
                    plain.counter.counts[1, default: 0] > plainBefore[1, default: 0]
            }
            for index in 0...1 {
                #expect(legacy.counter.counts[index, default: 0] - legacyBefore[index, default: 0]
                    == plain.counter.counts[index, default: 0] - plainBefore[index, default: 0])
            }
            #expect(legacy.counter.counts[2] == nil)
        }
    }

    private func wait(_ controller: UIViewController, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }
}

@MainActor
private final class ReplyFixture {
    var message: ChatMessage
    let rendered = RenderedMessageStore()
    let counter = MarkdownBlockBodyCounter()

    init(includeLegacyEmbed: Bool) {
        let embed = "![Visual](rc-visual:" + String(repeating: "a", count: 64) + ")\n\n"
        message = ChatMessage(role: .codex,
            text: "## Settled heading\n\n" + (includeLegacyEmbed ? embed : "") + "Live tail", isStreaming: true)
    }
}

private struct ReplyView: View {
    let fixture: ReplyFixture

    var body: some View {
        ChatBubble(message: fixture.message, renderedMessages: fixture.rendered,
                   onFork: nil, onEditAsFork: nil, onCountChanges: nil, deliveryActions: nil)
            .environment(\.markdownBlockBodyCounter, fixture.counter)
            .frame(width: 320)
    }
}
