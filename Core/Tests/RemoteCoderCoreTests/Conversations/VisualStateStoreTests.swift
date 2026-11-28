import Foundation
import Testing
@testable import RemoteCoderCore

struct VisualStateStoreTests {
    @Test func reconnectKeepsUnknownAndNeverPublishesAnOlderRevision() async throws {
        let host = Host()
        let store = VisualStateStore(read: { _ in try await host.read() }, write: { _, json in await host.write(json) })
        let visual = VisualID(conversation: ConversationAddress(hostID: UUID(), threadID: "test"), title: "Checklist")
        await #expect(throws: VisualStateError.self) { try await store.load(visual) }
        await #expect(throws: VisualStateError.self) { try await store.save("true", for: visual, from: UUID()) }
        #expect(await host.writes == 0)
        await host.setAvailable(true)
        let origin = UUID(), peer = UUID()
        let own = await store.updates(for: visual, to: origin)
        let elsewhere = await store.updates(for: visual, to: peer)
        #expect(try await store.load(visual).json == nil)
        let saving = Task { try await store.save("true", for: visual, from: origin) }
        var peerEvents = elsewhere.makeAsyncIterator()
        #expect(await peerEvents.next()?.json == "true")
        #expect(try await store.load(visual).json == "true")
        try await store.flush(visual.conversation)
        #expect(try await saving.value.revision == 1)
        await store.changed(visual, revision: 1)
        await store.forget(visual.conversation)
        var ownEvents = own.makeAsyncIterator()
        #expect(await ownEvents.next() == nil)
        #expect(await peerEvents.next() == nil)
        #expect(try await store.load(visual).revision == 1)
        await store.connectionLost()
        #expect(await store.known(visual) == nil)
        await #expect(throws: VisualStateError.self) { try await store.load(visual) }
        await store.connectionRestored()
        #expect(try await store.load(visual).revision == 1)
    }

    private actor Host {
        private var available = false
        private var state = VisualState(title: "Checklist", revision: 0, json: nil, path: "/visual-state/checklist.json")
        private(set) var writes = 0

        func setAvailable(_ value: Bool) { available = value }
        func read() throws -> VisualState {
            guard available else { throw VisualStateError.unavailable }
            return state
        }

        func write(_ json: String) -> VisualState {
            writes += 1
            state = VisualState(title: state.title, revision: state.revision + 1, json: json, path: state.path)
            return state
        }
    }
}
