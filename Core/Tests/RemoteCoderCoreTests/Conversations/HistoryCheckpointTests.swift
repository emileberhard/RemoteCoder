import Foundation
import Testing
@testable import RemoteCoderCore

struct HistoryCheckpointTests: ConversationHistoryFixtures {
    private let host = UUID()
    private let id = UUID()

    private func replies(_ range: Range<Int>) -> [CodexAppServerV2.ThreadItem] {
        range.map { .agentMessage(id: "reply-\($0)", text: "\($0) " + String(repeating: "A long saved reply. ", count: 200)) }
    }

    private func store(_ directory: URL, metrics: PersistenceMetrics = PersistenceMetrics()) -> ConversationCheckpointStore {
        ConversationCheckpointStore(hostID: host, directory: directory, primaryBudgetBytes: 512 * 1_024 * 1_024, metrics: metrics)
    }

    private func entryIDs(_ window: HistoryWindow?) -> [[String]]? {
        window?.items.pages.map { $0.elements.map(\.id) }
    }

    @Test func aNewReplyWritesOnlyItself() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let metrics = PersistenceMetrics()
        let writer = store(directory, metrics: metrics)
        var state = ConversationState(conversationID: id, threadID: "thread")
        state.merge(history(items: replies(0..<60)))
        try await writer.save(state.checkpoint, conversationID: id)
        let opening = try #require(metrics.snapshot()[.checkpoints])
        state.merge(history(items: replies(0..<61)))
        try await writer.save(state.checkpoint, conversationID: id)
        let added = try #require(metrics.snapshot()[.checkpoints])
        #expect(opening.bytes > 400_000)
        #expect(added.bytes - opening.bytes < 40_000)
        #expect(try #require(added.checkpoint).inputBytes - #require(opening.checkpoint).inputBytes < 40_000)
        let restored = try #require(try await store(directory).load(id))
        #expect(restored.turns == state.checkpoint.turns)
        #expect(entryIDs(restored.historyWindow) == entryIDs(state.checkpoint.historyWindow))
        await writer.retire()
    }

    @Test func aChangedReplyAndADroppedReplyAreSaved() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = store(directory)
        var state = ConversationState(conversationID: id, threadID: "thread")
        state.merge(history(items: replies(0..<4)))
        try await writer.save(state.checkpoint, conversationID: id)
        state.merge(history(items: [.agentMessage(id: "reply-0", text: "Rewritten")]))
        try await writer.save(state.checkpoint, conversationID: id)
        let window = try #require(try await store(directory).load(id)?.historyWindow)
        let saved = try #require(state.checkpoint.historyWindow)
        #expect(window.items.pages.flatMap(\.elements) == saved.items.pages.flatMap(\.elements))
        await writer.retire()
    }

    @Test func historySavedAsOneRecordStaysReadable() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var state = ConversationState(conversationID: id, threadID: "thread")
        state.merge(history(items: replies(0..<3)))
        let writer = store(directory)
        try await writer.save(state.checkpoint, conversationID: id)
        await writer.retire()
        let window = try #require(state.checkpoint.historyWindow)
        let database = try CheckpointDatabase(url: directory.appending(path: "\(id).sqlite"), access: .persistence)
        var records = try database.read().filter { !$0.key.hasPrefix("history") }
        records.append(.init(key: "history", data: try JSONEncoder().encode(window)))
        _ = try database.replace(records, retaining: Set(records.map(\.key)))
        let restored = try #require(try await store(directory).load(id)?.historyWindow)
        #expect(restored.items.pages.flatMap(\.elements) == window.items.pages.flatMap(\.elements))
        #expect(restored.turns.map(\.id) == window.turns.map(\.id))
    }
}
