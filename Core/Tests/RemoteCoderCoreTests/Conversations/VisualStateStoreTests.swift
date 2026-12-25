import Foundation
import Testing
@testable import RemoteCoderCore

struct VisualStateStoreTests {
    @Test func reconnectKeepsUnknownAndNeverPublishesAnOlderRevision() async throws {
        let host = Host()
        let store = VisualStateStore(read: { _ in try await host.read() }, write: { _, json in await host.write(json) })
        let visual = VisualID(conversation: ConversationAddress(hostID: UUID(), threadID: "test"), title: "Checklist")
        await #expect(throws: VisualStateError.self) { try await store.load(visual) }
        let refused = try await store.stageSave("true", for: visual, from: UUID())
        await store.flush(visual.conversation)
        await #expect(throws: VisualStateError.self) { try await refused.value() }
        #expect(await host.writes == 0)
        await host.setAvailable(true)
        let origin = UUID(), peer = UUID()
        let own = await store.updates(for: visual, to: origin)
        let elsewhere = await store.updates(for: visual, to: peer)
        #expect(try await store.load(visual).json == nil)
        let saving = Task { try await store.stageSave("true", for: visual, from: origin).value() }
        var peerEvents = elsewhere.makeAsyncIterator()
        #expect(await peerEvents.next()?.json == "true")
        #expect(try await store.load(visual).json == "true")
        await store.flush(visual.conversation)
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

    @Test(.timeLimit(.minutes(1)))
    func flushJoinsAColdSaveBeforeSubmitting() async throws {
        let readStarted = AsyncStream<Void>.makeStream()
        let releaseRead = AsyncStream<Void>.makeStream()
        let host = Host()
        await host.setAvailable(true)
        let visual = VisualID(conversation: .init(hostID: UUID(), threadID: "save-before-send"), title: "Checklist")
        let store = VisualStateStore(read: { _ in
            readStarted.continuation.yield(())
            for await _ in releaseRead.stream { break }
            return try await host.read()
        }, write: { _, json in await host.write(json) })
        let load = Task { try await store.load(visual) }
        var started = readStarted.stream.makeAsyncIterator()
        _ = await started.next()
        let receipt = try await store.stageSave(#"{"packed":true}"#, for: visual, from: UUID())
        let submitted = Task {
            await store.flush(visual.conversation)
            return await store.known(in: visual.conversation)[visual]
        }
        #expect(await host.writes == 0)
        releaseRead.continuation.yield(())
        releaseRead.continuation.finish()
        _ = try await load.value
        let saved = try await receipt.value()
        #expect(await submitted.value == saved)
        #expect(saved.revision == 1)
        #expect(saved.json == #"{"packed":true}"#)
    }

    @Test(.timeLimit(.minutes(1)))
    func changeFetchesAnnouncedRevisionAfterSharingAnOlderRead() async throws {
        let readStarted = AsyncStream<Void>.makeStream()
        let releaseRead = AsyncStream<Void>.makeStream()
        let host = Host()
        await host.setAvailable(true)
        let first = await host.write("1")
        let visual = VisualID(conversation: .init(hostID: UUID(), threadID: "cross-device"), title: "Checklist")
        let store = VisualStateStore(read: { _ in
            let snapshot = try await host.read()
            if snapshot.revision == 1 {
                readStarted.continuation.yield(())
                for await _ in releaseRead.stream { break }
            }
            return snapshot
        }, write: { _, json in await host.write(json) })
        var listener = await store.updates(for: visual, to: UUID()).makeAsyncIterator()
        let load = Task { try await store.load(visual) }
        var started = readStarted.stream.makeAsyncIterator()
        _ = await started.next()
        let second = await host.write("2")
        await store.changed(visual, revision: second.revision)
        releaseRead.continuation.yield(())
        releaseRead.continuation.finish()
        #expect(try await load.value == first)
        #expect(await listener.next() == second)
        #expect(await store.known(visual) == second)
    }

    @Test(.timeLimit(.minutes(1)))
    func replacedListenerSurvivesEarlierRegistrationTermination() async throws {
        let host = Host()
        await host.setAvailable(true)
        let visual = VisualID(conversation: .init(hostID: UUID(), threadID: "same-surface"), title: "Checklist")
        let store = VisualStateStore(read: { _ in try await host.read() }, write: { _, json in await host.write(json) })
        _ = try await store.load(visual)
        let surface = UUID()
        var old = await store.updates(for: visual, to: surface).makeAsyncIterator()
        var replacement = await store.updates(for: visual, to: surface).makeAsyncIterator()
        #expect(await old.next() == nil)
        let receipt = try await store.stageSave("42", for: visual, from: UUID())
        #expect(await replacement.next()?.json == "42")
        await store.flush(visual.conversation)
        #expect(try await receipt.value().revision == 1)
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
