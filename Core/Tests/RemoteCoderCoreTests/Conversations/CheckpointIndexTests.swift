import Foundation
import Testing
@testable import RemoteCoderCore

struct CheckpointIndexTests: ConversationHistoryFixtures {
    private func chat(_ thread: String, replies: Int, local: String? = nil) -> ConversationState {
        var state = ConversationState(conversationID: UUID(), threadID: thread)
        state.merge(history(items: (0..<replies).map { .agentMessage(id: "reply-\($0)", text: String(repeating: "r", count: 4_096)) },
                            threadID: thread))
        if let local { state.submit(ChatMessage(role: .user, text: local)) }
        return state
    }

    private func setReadable(_ readable: Bool, _ id: UUID, in directory: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: readable ? 0o600 : 0o000],
            ofItemAtPath: directory.appending(path: "\(id).sqlite").path)
    }

    @Test func aLaterLaunchReadsOnlyTheChatsThatChanged() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settled = chat("settled", replies: 3)
        let pending = chat("pending", replies: 1, local: "Not sent yet")
        var changed = chat("changed", replies: 1)
        let first = ConversationCheckpointStore(hostID: UUID(), directory: directory, primaryBudgetBytes: 1_000_000)
        for state in [settled, pending, changed] { try await first.save(state.checkpoint, conversationID: state.conversationID) }
        await first.checkpointWALs()
        let saved = try #require(await first.inventory(threadIDs: [:]))

        changed.submit(ChatMessage(role: .user, text: "Written after the index"))
        try await first.save(changed.checkpoint, conversationID: changed.conversationID)
        for id in [settled.conversationID, pending.conversationID] { try setReadable(false, id, in: directory) }
        defer { for id in [settled.conversationID, pending.conversationID] { try? setReadable(true, id, in: directory) } }

        let next = ConversationCheckpointStore(hostID: UUID(), directory: directory, primaryBudgetBytes: 1_000_000)
        #expect(try await next.conversationIDs().count == 3)
        let entries = Dictionary(uniqueKeysWithValues: try #require(await next.inventory(threadIDs: [:])).entries.map { ($0.conversationID, $0) })
        for before in saved.entries where before.conversationID != changed.conversationID {
            let after = try #require(entries[before.conversationID])
            #expect(after.contents == before.contents)
            #expect(after.threadID == before.threadID)
            #expect(after.protected == before.protected)
            #expect(after.primaryPayloadBytes == before.primaryPayloadBytes)
            #expect(after.physicalFileBytes == before.physicalFileBytes)
        }
        #expect(entries[changed.conversationID]?.protected == true)
    }

    @Test func aChatIsReadBeforeItsStorageIsReclaimed() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pending = chat("pending", replies: 2, local: "Not sent yet")
        let host = UUID()
        let first = ConversationCheckpointStore(hostID: host, directory: directory, primaryBudgetBytes: 1_000_000)
        try await first.save(pending.checkpoint, conversationID: pending.conversationID)
        await first.checkpointWALs()
        let files = try #require(CheckpointIndex.Files(database: directory.appending(path: "\(pending.conversationID).sqlite")))
        try await CheckpointIndex(entries: [pending.conversationID: .init(files: files, threadID: "pending", localBytes: 0,
            historyExhausted: false, contents: .init(pending.checkpoint))]).write(to: directory)

        let next = ConversationCheckpointStore(hostID: host, directory: directory, budgetBytes: 1, primaryBudgetBytes: 1_000_000)
        let other = chat("other", replies: 1)
        try await next.save(other.checkpoint, conversationID: other.conversationID)
        let kept = try #require(try await next.load(pending.conversationID))
        #expect(kept.submissions.count == 1)
    }

    @Test func aChatWhoseOpeningWasInterruptedIsStillCountedFromItsContents() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settled = chat("settled", replies: 3)
        let first = ConversationCheckpointStore(hostID: UUID(), directory: directory, primaryBudgetBytes: 1_000_000)
        try await first.save(settled.checkpoint, conversationID: settled.conversationID)
        let next = ConversationCheckpointStore(hostID: UUID(), directory: directory, primaryBudgetBytes: 1_000_000)
        let opening = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await next.load(settled.conversationID)
        }
        await #expect(throws: CancellationError.self) { try await opening.value }
        _ = try await next.conversationIDs()
        let entry = try #require(await next.inventory(threadIDs: [:])?.entries.first)
        #expect(entry.primaryPayloadBytes == 0)
        #expect(entry.protected == false)
        #expect(entry.contents?.itemCount == 3)
    }

    @Test func anUnreadableIndexIsRebuiltFromTheChats() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settled = chat("settled", replies: 3)
        let first = ConversationCheckpointStore(hostID: UUID(), directory: directory, primaryBudgetBytes: 1_000_000)
        try await first.save(settled.checkpoint, conversationID: settled.conversationID)
        await first.checkpointWALs()
        try Data("{".utf8).write(to: directory.appending(path: "index.json"))
        let next = ConversationCheckpointStore(hostID: UUID(), directory: directory, primaryBudgetBytes: 1_000_000)
        #expect(try await next.conversationIDs() == [settled.conversationID])
        await next.checkpointWALs()
        #expect(try CheckpointIndex.read(from: directory).entries[settled.conversationID]?.contents.itemCount == 3)
    }
}
