import Foundation
import Synchronization
import Testing
@testable import RemoteCoderCore

struct HistoryGenerationTests {
    enum Invalidation: CaseIterable, Sendable {
        case thread, all, evicted
    }

    @Test(arguments: Invalidation.allCases)
    func heldReadsCannotPublishAfterInvalidation(_ invalidation: Invalidation) async throws {
        try await withService { service, gateway in
            await gateway.holdNextRead(.page)
            let read = Task { try await service.openTail(header: gateway.header, base: nil, bypassCache: true) }
            await gateway.waitForHeldRead()
            await invalidate(service, with: invalidation)
            await gateway.releaseHeldRead()
            await #expect(throws: HistoryReadFailure.invalidated) { try await read.value }
            #expect(await service.cachedConversation(header: gateway.header) == nil)
            let fresh = try await service.openTail(header: gateway.header, base: nil, bypassCache: true)
            #expect(fresh.window.turns.last?.entries.last?.item == .agentMessage(id: "a19", text: "A19"))
        }
    }

    @Test(arguments: Invalidation.allCases)
    func aRefreshHeldInReadHeaderCannotAdoptANewFence(_ invalidation: Invalidation) async throws {
        try await withService { service, gateway in
            await gateway.holdNextRead(.header)
            let read = Task { try await service.refreshTail(threadID: gateway.header.id, base: nil, bypassCache: true) }
            await gateway.waitForHeldRead()
            await invalidate(service, with: invalidation)
            await gateway.releaseHeldRead()
            await #expect(throws: HistoryReadFailure.invalidated) { try await read.value }
            #expect(await gateway.pageReads == 0)
            let fresh = try await service.refreshTail(threadID: gateway.header.id, base: nil, bypassCache: true)
            #expect(fresh.window.turns.last?.entries.last?.item == .agentMessage(id: "a19", text: "A19"))
        }
    }

    @Test func invalidationBetweenPagesCannotPublishAMixedCheckpoint() async throws {
        let betweenPages = Mutex<GatewayHistoryService?>(nil)
        let invalidation = Mutex<Task<Void, Never>?>(nil)
        try await withService(now: {
            betweenPages.withLock { $0.take() }?.assumeIsolated { service in
                let task = Task.immediate { await service.invalidate(threadID: "fixture") }
                invalidation.withLock { $0 = task }
            }
            return Date(timeIntervalSince1970: 1_000)
        }) { service, gateway in
            betweenPages.withLock { $0 = service }
            let checkpoint = CodexAppServerV2.ThreadObservationCheckpoint(turnsBackwardsCursor: nil,
                itemsBackwardsCursor: "59", activeTurn: nil, historyUnavailable: false, liveItems: [])
            await #expect(throws: HistoryReadFailure.invalidated) {
                try await service.observationCheckpoint(header: gateway.header, checkpoint: checkpoint, previous: nil)
            }
            #expect(await gateway.pageReads == 1)
            await invalidation.withLock { $0 }?.value
            let fresh = try await service.observationCheckpoint(header: gateway.header, checkpoint: checkpoint, previous: nil)
            #expect(fresh.entries.count == 60)
        }
    }

    private func withService(now: @escaping @Sendable () -> Date = { .now },
                             _ body: (GatewayHistoryService, HistoryGatewayFixture) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gateway = HistoryGatewayFixture()
        try await body(GatewayHistoryService(gateway: gateway,
            cache: HistoryPageCache(directory: directory, diskBudgetBytes: 0), now: now), gateway)
    }

    private func invalidate(_ service: GatewayHistoryService, with invalidation: Invalidation) async {
        switch invalidation {
        case .thread: await service.invalidate(threadID: "fixture")
        case .all: await service.invalidateAll()
        case .evicted:
            for index in 0..<65 { await service.invalidate(threadID: "other-\(index)") }
        }
    }
}
