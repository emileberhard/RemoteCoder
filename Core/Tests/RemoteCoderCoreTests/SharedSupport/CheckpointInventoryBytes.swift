import Testing
@testable import RemoteCoderCore

extension ConversationCheckpointStore {
    func inventoriedFileBytes() async throws -> Int {
        _ = try await conversationIDs()
        return try #require(inventory(threadIDs: [:])).totals.physicalFileBytes
    }
}
