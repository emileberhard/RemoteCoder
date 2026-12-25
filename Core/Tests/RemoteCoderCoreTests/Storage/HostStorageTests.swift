import Foundation
import Testing
@testable import RemoteCoderCore

struct HostStorageTests {
    @Test func existingDeviceHostAndAccountPathsStayStable() throws {
        let host = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let account = try #require(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let root = URL.applicationSupportDirectory.appending(path: "RemoteCoder")
        #expect(HostStorage.live.directory(for: .device).path == root.path)
        #expect(HostStorage.live.directory(for: .host(host)).path == root.appending(path: "hosts/\(host.uuidString)").path)
        #expect(HostStorage.live.directory(for: .account(host: host, account: account)).path
            == root.appending(path: "hosts/\(host.uuidString)/accounts/\(account.uuidString)").path)
    }

    @MainActor
    @Test func workingDirectoryAndPinsAreKeyedPerHost() {
        let defaults = InMemoryDefaults()
        let mini = UUID()
        let book = UUID()

        HostPreferences.setWorkingDirectory("/Users/developer/mini-repo", hostID: mini, defaults: defaults)
        HostPreferences.setWorkingDirectory("/Users/developer/book-repo", hostID: book, defaults: defaults)
        #expect(HostPreferences.workingDirectory(hostID: mini, defaults: defaults) == "/Users/developer/mini-repo")
        #expect(HostPreferences.workingDirectory(hostID: book, defaults: defaults) == "/Users/developer/book-repo")
        #expect(HostPreferences.workingDirectoryKey(hostID: mini) != HostPreferences.workingDirectoryKey(hostID: book))
        #expect(HostPreferences.workingDirectoryKey(hostID: nil) == "codexWorkingDirectory")

        #expect(ConversationPinStore.storageKey(hostID: nil) == ConversationPinStore.legacyStorageKey)
        #expect(ConversationPinStore.storageKey(hostID: mini) != ConversationPinStore.storageKey(hostID: book))
    }

    @Test func sessionIndexMetadataAndUsageStayOnTheirOwnHost() async throws {
        let mini = UUID()
        let book = UUID()
        let temporary = TemporaryHostStorage()
        defer { temporary.cleanUp() }

        let miniConversation = UUID()
        let bookConversation = UUID()
        await ConversationIndex(hostID: mini, storage: temporary.storage).record(sessionID: "0199", conversationID: miniConversation)
        await ConversationIndex(hostID: book, storage: temporary.storage).record(sessionID: "0199", conversationID: bookConversation)
        #expect(await ConversationIndex(hostID: mini, storage: temporary.storage).conversationID(for: "0199") == miniConversation)
        #expect(await ConversationIndex(hostID: book, storage: temporary.storage).conversationID(for: "0199") == bookConversation)

        let metadata = ConversationMetadata(
            sessionID: "0199",
            modelID: "gpt-5.6-sol",
            reasoningSelectionID: "high",
            updatedAt: Date(timeIntervalSince1970: 1_757_500_000)
        )
        try await ConversationMetadataStore(hostID: mini, storage: temporary.storage).save(SessionMetadataLocalState(acknowledged: ["0199": metadata]))
        #expect(try await ConversationMetadataStore(hostID: mini, storage: temporary.storage).load().acknowledged["0199"]?.modelID == "gpt-5.6-sol")
        #expect(try await ConversationMetadataStore(hostID: book, storage: temporary.storage).load().acknowledged.isEmpty)

        let miniVoiceHistory = RealtimeVoiceHistoryStore(hostID: mini, storage: temporary.storage)
        await miniVoiceHistory.append(role: .user, text: "mini call", date: Date(), threadID: "0199")
        await miniVoiceHistory.flush()
        #expect(await RealtimeVoiceHistoryStore(hostID: mini, storage: temporary.storage).entries(for: "0199").count == 1)
        #expect(await RealtimeVoiceHistoryStore(hostID: book, storage: temporary.storage).entries(for: "0199").isEmpty)
    }
}
