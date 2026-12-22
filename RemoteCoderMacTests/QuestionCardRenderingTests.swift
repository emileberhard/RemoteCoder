import AppKit
import Observation
import SwiftUI
import Testing
@testable import RemoteCoder

@Suite(.serialized)
@MainActor
struct QuestionCardRenderingTests {
    @Test func mountedCardSurvivesTwoQuestionsThenOneThenNone() async throws {
        let fixture = QuestionRenderingFixture(prompt: makePrompt())
        let hosted = HostedWindow()
        let view = NSHostingView(rootView: QuestionRenderingFixtureView(fixture: fixture).environment(AppThemeStore()))
        let controller = NSViewController()
        controller.view = view
        hosted.show(controller)
        defer { fixture.editor.stop(); hosted.close() }
        func shows(_ indices: [Int]) async -> Bool {
            await waitUntil {
                view.layoutSubtreeIfNeeded()
                return fixture.editor.flow.indices == indices
            }
        }
        #expect(await shows([0, 1]))
        fixture.editor.flow.setFreeText("Keep this draft", at: 1)
        fixture.editor.flow.jump(to: 1)

        fixture.prompt = makePrompt(first: .answered)
        #expect(await shows([1]))
        #expect(fixture.editor.flow.current == 1)
        #expect(fixture.editor.flow.freeText(at: 1) == "Keep this draft")

        fixture.prompt = makePrompt(first: .answered, second: .dismissed)
        #expect(await shows([]))
        #expect(!fixture.editor.flow.canSend)

        fixture.prompt = makePrompt()
        #expect(await shows([0, 1]))
        fixture.prompt.deliveries = [.init(id: UUID(), status: .accepted, indices: [0, 1])]
        #expect(await shows([]))
        #expect(!fixture.prompt.isPending)
    }

    @Test func retainedDotsKeepOriginalIdentityAndCanRenderAfterTheirFlowShrinks() throws {
        var flow = QuestionFlow(questions: [
            .init(title: "First", options: ["A"]),
            .init(title: "Second", options: ["B"]),
            .init(title: "Third", options: [])
        ])
        flow.updateIndices([0, 2])
        let dots = QuestionProgressDots(flow: flow) { flow.jump(to: $0) }
        #expect(dots.dots.map(\.id) == [0, 2])
        #expect(dots.dots.map(\.isAnswered) == [true, false])
        dots.onSelect(2)
        #expect(flow.current == 2, "Selection carries the original index, not a position in the filtered list")

        flow.setFreeText("A newer draft", at: 2)
        flow.updateIndices([2])
        dots.onSelect(0)
        #expect(flow.current == 2, "A delayed action for a removed question must be ignored")
        let movedToRemovedQuestion = flow.jump(to: 0)
        #expect(!movedToRemovedQuestion)
        #expect(dots.dots.map(\.isAnswered) == [true, false], "Old labels must read immutable values")
        let renderer = ImageRenderer(content: dots.environment(AppThemeStore()).frame(width: 300))
        #expect(renderer.cgImage != nil)

        flow.updateIndices([])
        dots.onSelect(2)
        let movedInRetiredFlow = flow.jump(to: 2)
        #expect(!movedInRetiredFlow)
        #expect(flow.indices.isEmpty)
        let retiredRenderer = ImageRenderer(content: dots.environment(AppThemeStore()).frame(width: 300))
        #expect(retiredRenderer.cgImage != nil, "Even a fully retired dot snapshot must remain safe to evaluate")
    }
}

@MainActor @Observable
private final class QuestionRenderingFixture {
    var prompt: QuestionPrompt
    let editor: QuestionEditor

    init(prompt: QuestionPrompt) {
        self.prompt = prompt
        editor = QuestionEditor(prompt: prompt,
            submit: { _, _ in Issue.record("Rendering must not submit an answer"); return UUID() },
            dismiss: { Issue.record("Rendering must not dismiss a question") },
            refresh: {}, allowResend: { _ in Issue.record("Rendering must not resend") })
    }
}

private struct QuestionRenderingFixtureView: View {
    let fixture: QuestionRenderingFixture

    var body: some View {
        ScrollView {
            QuestionCard(prompt: fixture.prompt, editor: fixture.editor).padding()
        }
    }
}
