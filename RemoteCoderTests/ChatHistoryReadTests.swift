import Foundation
import Testing
@testable import RemoteCoder

@MainActor
struct ChatHistoryReadTests {
    private let threadID = "claude_44444444-0000-0000-0000-000000000004"

    @Test(.timeLimit(.minutes(2))) func ordinaryReturnWaitsForTheTailInsteadOfPresentingAnOlderWindow() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let (chat, gateway) = try await fixture.openHistory(threadID: threadID, entries: 2_100)
        try await chat.pageFarBack()
        let session = try #require(chat.selectedConversation)
        let older = await session.snapshot()
        try #require(older.items.endsAtNewerHistoryEdge)
        chat.showTranscript(identity: "return", threadID: threadID)
        #expect(chat.presentedStream.items.isEmpty)
        _ = chat.beginResumeLoad(threadID: threadID)
        await chat.adopt(session)
        #expect(chat.presentedStream.items.isEmpty)
        #expect(chat.endsAtNewerHistoryEdge)
        #expect(chat.streamItems.count == older.items.count)
        chat.finishResumeLoad()
        chat.historyEdges.retainFailedOpening()
        #expect(chat.presentedStream.items.endsAtNewerHistoryEdge)
        #expect(chat.historyEdgeStatus[.newer] == .failed)
        _ = chat.beginResumeLoad(threadID: threadID)
        #expect(chat.presentedStream.items.isEmpty)
        let read = await session.beginHistoryRead()
        let history = GatewayHistoryService(gateway: gateway, cache: HistoryPageCache(
            directory: fixture.temporaryStorage.storage.root.appending(path: "return-pages")))
        let tail = try await history.openTail(header: gateway.header, base: read.base)
        await chat.applyConversationSnapshot(tail, read: read, from: session, source: "gateway")
        chat.finishResumeLoad()
        #expect(chat.messages.last?.text == "Message 2099")
        #expect(!chat.presentedStream.items.endsAtNewerHistoryEdge)
    }
}
