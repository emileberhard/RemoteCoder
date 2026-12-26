import Foundation
import Testing
@testable import RemoteCoderCore

struct ConversationHeaderRetentionTests {
    @Test func aWindowThatFitsUsesTheLatestCopyAndIgnoresPriorityForDisplayOrder() throws {
        let older = try ThreadFixture.basic("b", updatedAt: 1)
        let revised = try ThreadFixture.basic("b", updatedAt: 2)
        let tied = try ThreadFixture.basic("a", updatedAt: 2)
        let pinned = try ThreadFixture.basic("c", updatedAt: 1)
        let kept = ConversationHeaderRetention.retain([older, pinned, revised, tied], prioritizing: ["b"], pinned: ["c"], promoting: [])
        #expect(kept.threads == [tied, revised, pinned])
        #expect(!kept.discarded)
    }

    @Test func countBoundKeepsProtectedPinnedAndBrowsedHeadersBeforeTheNewest() throws {
        let headers = try (0..<1_100).map { try ThreadFixture.basic("thread-\($0)", updatedAt: Int64($0)) }
        let kept = ConversationHeaderRetention.retain(headers, prioritizing: [headers[0].id], pinned: [headers[1].id], promoting: [headers[2].id])
        #expect(kept.discarded)
        #expect(kept.threads.count == ConversationHeaderRetention.countLimit)
        let newest = try #require(headers.last)
        #expect(Set(kept.threads.map(\.id)).isSuperset(of: [headers[0].id, headers[1].id, headers[2].id, newest.id]))
        #expect(!kept.threads.contains { $0.id == headers[3].id })
        #expect(kept.threads == ConversationHeaderRetention.retain(Array(headers.reversed()), prioritizing: [headers[0].id], pinned: [headers[1].id], promoting: [headers[2].id]).threads)
    }

    @MainActor @Test func onlyProtectedSubagentsStayAndASavedOneSurvivesTheNextLaunch() async throws {
        let temporary = TemporaryHostStorage()
        let defaults = InMemoryDefaults()
        defer { temporary.cleanUp() }
        let target = ExecutionTarget(hostID: UUID())
        let directory = temporary.storage.directory(for: .target(hostID: target.hostID))
        let gateway = ProjectReadGateway()
        func launch() -> ConversationList {
            ConversationList(service: GatewayHistoryService(gateway: gateway,
                cache: HistoryPageCache(directory: directory.appending(path: "pages"))), marksRemote: gateway,
                hostID: target.hostID, threadStore: ConversationHeaderStore.scoped(to: target, storage: temporary.storage),
                marksStore: ConversationMarksStore(directory: directory), defaults: defaults)
        }
        let root = try ThreadFixture.basic("root", updatedAt: 1)
        var open = try ThreadFixture.basic("open-child", updatedAt: 2)
        open.agentClassification = .child(ConversationAgentRelation(parentThreadId: root.id, parentAccountId: nil, agentId: "worker"))
        let finished = try ThreadFixture.basic("finished-child", updatedAt: 3, fields: ["parentThreadId": root.id])
        await ConversationHeaderStore.scoped(to: target, storage: temporary.storage)
            .save(snapshot: .init(threads: [finished, open, root], lastSuccessfulRefreshAt: nil, revision: 1))
        let list = launch()
        #expect(await list.knownThread(id: finished.id) == finished)
        #expect(list.setProtectedThreadIDs([open.id]))
        await list.record(root)
        #expect(list.threads.map(\.id) == [open.id, root.id])
        #expect(!list.hasDiscardedHeaders)
        #expect(await launch().knownThread(id: open.id) == open)

        await list.forget(open.id)
        let restored = launch()
        #expect(await restored.knownThread(id: open.id) == nil)
        #expect(await restored.knownThread(id: root.id) == root)
    }

    @Test func previewsAreBoundedWhenReadFromTheWireAndFromCaches() throws {
        let long = String(repeating: "🦊", count: 2_000) + " tail"
        let wire = try ThreadFixture.basic("wire", updatedAt: 1, preview: long)
        #expect(wire.preview == String(repeating: "🦊", count: ConversationHeader.previewCharacterLimit))
        var cached = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        cached["preview"] = long
        #expect(try JSONDecoder().decode(ConversationHeader.self, from: JSONSerialization.data(withJSONObject: cached)) == wire)
    }
}
