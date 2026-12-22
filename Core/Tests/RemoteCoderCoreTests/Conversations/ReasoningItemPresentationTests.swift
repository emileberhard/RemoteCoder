import Testing

@testable import RemoteCoderCore

struct ReasoningItemPresentationTests {
    @Test(arguments: [
        (["**Checking swap usage**", "**Designing broker isolation**"], [], ["Checking swap usage\nDesigning broker isolation"]),
        (["**Checking sw"], [], ["Checking sw"]),
        (["I should check the logs.\n\nThen compare both hosts."], [], ["I should check the logs.", "Then compare both hosts."]),
        (["**Planning**\n\nRead the parser first."], [], ["Planning", "Read the parser first."]),
        ([" "], ["Raw reasoning."], ["Raw reasoning."]),
        (["", "  "], [], nil),
        (["**  **"], [], nil),
    ] as [([String], [String], [String]?)])
    func reasoningShowsItsFirstLineAndKeepsTheRestForDetails(summary: [String], content: [String], expected: [String]?) {
        let event = ConversationItemPresentation.event(jobID: "job", sequence: 0, timestamp: nil,
                                                       item: .reasoning(id: "r", summary: summary, content: content))
        #expect(event.map { [$0.subtitle ?? ""] + $0.details.map(\.value) } == expected)
    }
}
