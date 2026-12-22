#if canImport(RemoteCoderCore)
@testable import RemoteCoderCore
#else
@testable import RemoteCoder
#endif

func makePrompt(first: QuestionRecord.Slot.Resolution = .pending,
                second: QuestionRecord.Slot.Resolution = .pending) -> QuestionPrompt {
    let record = QuestionRecord(itemId: "q", turnId: "turn", ordinal: 956, askedAtMs: nil, revision: 1,
        questions: [first, second].enumerated().map { index, resolution in
            .init(index: index, title: "Question \(index)", options: ["A", "B"], resolution: resolution,
                  answer: resolution == .answered ? .init(text: "A", itemId: "reply", clientId: nil, ordinal: 976, atMs: nil) : nil)
        })
    return .init(record: record, epoch: "fixture-epoch", isCurrent: true, deliveries: [])
}
