import Testing

@testable import RemoteCoderCore

struct ToolItemPresentationTests {
    private func event(_ item: CodexAppServerV2.ThreadItem, completed: Bool = true) throws -> JobTimelineEvent {
        try #require(ConversationItemPresentation.event(jobID: "job", sequence: 0, timestamp: nil, item: item,
                                                         completed: completed))
    }

    @Test func aRunningSearchReadsAsInProgressUntilItCompletes() throws {
        let search = CodexAppServerV2.ThreadItem.webSearch(id: "s", query: "Artemis II launch", action: nil)
        #expect(try event(search, completed: false).kind == .toolCall)
        #expect(try event(search).kind == .toolResult)
    }

    @Test func aFailedToolWithoutArgumentsShowsNoArgumentsDetail() throws {
        let failed = try event(.dynamicToolCall(id: "d", namespace: nil, tool: "search_web", status: .failed,
                                                arguments: .object([:]), success: false, contentItems: nil,
                                                durationMs: 40, media: []))
        #expect(failed.kind == .toolError)
        #expect(failed.subtitle == "search_web")
        #expect(failed.details.map(\.label) == ["tool", "status", "duration_ms"])
    }
}
