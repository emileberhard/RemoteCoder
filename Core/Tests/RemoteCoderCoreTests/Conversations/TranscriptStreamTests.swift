import Foundation
import Testing
@testable import RemoteCoderCore

struct TranscriptStreamTests {
    private let prompt = ChatStreamItem.message(ChatMessage(role: .user, text: "Explain"))
    private let replyID = UUID()

    private func reply(_ text: String, isStreaming: Bool = true) -> ChatStreamItem {
        .message(ChatMessage(id: replyID, role: .codex, text: text, date: Date(timeIntervalSince1970: 1), isStreaming: isStreaming))
    }

    @Test func streamingTextGrowthAloneIsNotARowChange() {
        let shown = TranscriptStream([prompt, reply("Hello")])
        let next = TranscriptStream([prompt, reply("Hello, wor")], following: shown)
        #expect(next == shown)
        #expect(next.items == [prompt, reply("Hello, wor")])
    }

    @Test func aChangedRowLeavesTheOthersAlone() {
        let shown = TranscriptStream([prompt, reply("Hello")])
        let completed = TranscriptStream([prompt, reply("Hello, world", isStreaming: false)], following: shown)
        #expect(completed.revisions[0] == shown.revisions[0])
        #expect(completed.revisions[1] != shown.revisions[1])
        let edited = TranscriptStream([prompt, reply("Hello!", isStreaming: false)], following: completed)
        #expect(edited.revisions[1] != completed.revisions[1])
        guard case .message(var steered) = reply("Hello, wor") else { return }
        steered.delivery = .steered
        #expect(TranscriptStream([prompt, .message(steered)], following: shown) != shown)
    }

    @Test func rowsKeepTheirRevisionWhenOlderOnesArrive() {
        let shown = TranscriptStream([prompt, reply("Hello")])
        let edge = ChatStreamItem.historyEdge(HistoryEdge(kind: .older, cursor: "c1"))
        let next = TranscriptStream([edge, prompt, reply("Hello")], following: shown)
        #expect(next != shown)
        #expect(Array(next.revisions.dropFirst()) == shown.revisions)
    }

    @Test func separateChatsShareNoRevisions() {
        #expect(TranscriptStream([prompt]) != TranscriptStream([prompt]))
    }

    @Test func aRowOrTwoAtTheEndContinuesTheChat() {
        let shown = TranscriptStream([prompt])
        #expect(TranscriptStream([prompt, reply("Hello")], following: shown).continues(shown))
        let thinking = TranscriptStream([prompt, .message(ChatMessage(role: .codex, text: "Thinking"))])
        #expect(TranscriptStream([prompt, reply("Hello")]).continues(thinking))
    }

    @Test func catchingUpDoesNotContinueTheChat() {
        let shown = TranscriptStream([prompt])
        let missed = (0..<8).map { ChatStreamItem.message(ChatMessage(role: .codex, text: "Missed \($0)")) }
        #expect(!TranscriptStream([prompt] + missed, following: shown).continues(shown))
        #expect(!TranscriptStream(missed + [prompt], following: shown).continues(shown))
        #expect(!shown.continues(.empty))
    }
}
