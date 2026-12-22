import Foundation
import Testing
@testable import RemoteCoderCore

struct HistoryInvalidationCacheTests {
    enum Scope: CaseIterable, Sendable { case thread, host, evicted }

    @Test(arguments: Scope.allCases)
    func invalidationRejectsAnOlderWriteEvenAfterItsEntryAndFenceWereRemoved(_ scope: Scope) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = HistoryPageCache(directory: directory)
        let key = HistoryPageKey(hostID: "host", provider: "native", threadID: "held", generation: 0, request: "tail")
        let startedAt = ContinuousClock.now
        try await cache.store(Data("original".utf8), for: key, startedAt: startedAt, readStartedAt: startedAt)
        switch scope {
        case .host: await cache.invalidate(hostID: key.hostID)
        case .thread, .evicted: await cache.invalidate(threadID: key.threadID, hostID: key.hostID)
        }
        if scope == .evicted {
            for index in 0..<64 { await cache.invalidate(threadID: "other-\(index)", hostID: key.hostID) }
        }
        await #expect(throws: HistoryReadFailure.invalidated) {
            try await cache.store(Data("stale".utf8), for: key, startedAt: startedAt, readStartedAt: startedAt)
        }
        #expect(await cache.value(for: key) == nil)
        #expect(await HistoryPageCache(directory: directory).value(for: key) == nil)
        try await cache.store(Data("current".utf8), for: key, startedAt: .now, readStartedAt: .now)
        #expect(await cache.value(for: key)?.data == Data("current".utf8))
        #expect(await HistoryPageCache(directory: directory).value(for: key)?.data == Data("current".utf8))
    }

    @Test func aRetainedCachedPageCanBeReusedAfterUnrelatedInvalidationMetadataEviction() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gateway = HistoryGatewayFixture()
        let service = GatewayHistoryService(gateway: gateway, cache: HistoryPageCache(directory: directory))
        let stored = try await service.openTail(header: gateway.header, base: nil)
        let reads = await gateway.pageReads
        for index in 0..<65 { await service.invalidate(threadID: "unrelated-\(index)") }
        let reused = try await service.openTail(header: gateway.header, base: stored.window)
        #expect(reused.window.turns.flatMap { $0.entries.map(\.item) } == stored.window.turns.flatMap { $0.entries.map(\.item) })
        #expect(await gateway.pageReads == reads)
    }
}
