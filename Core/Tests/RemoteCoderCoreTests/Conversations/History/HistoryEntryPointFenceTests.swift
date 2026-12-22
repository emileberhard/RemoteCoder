import Foundation
import Synchronization
import Testing
@testable import RemoteCoderCore

struct HistoryEntryPointFenceTests {
    enum Invalidation: CaseIterable, Sendable { case thread, all, evicted }

    @Test(arguments: Invalidation.allCases)
    func aRefreshHeldInReadHeaderCannotAdoptANewFence(_ invalidation: Invalidation) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gateway = EntryPointFenceGateway()
        let service = GatewayHistoryService(gateway: gateway, cache: HistoryPageCache(directory: directory))
        await gateway.holdHeader()
        let read = Task { try await service.refreshTail(threadID: "held", base: nil, bypassCache: true) }
        defer { await gateway.releaseHeader(); _ = await read.result }
        await gateway.waitForHeader()
        await invalidate(service, with: invalidation)
        await gateway.releaseHeader()
        switch await read.result {
        case .success: Issue.record("A refresh held in readHeader published after invalidation")
        case .failure(let error): #expect(error as? HistoryReadFailure == .invalidated)
        }
        #expect(await gateway.itemReads == 0)
        let fresh = try await service.refreshTail(threadID: "held", base: nil, bypassCache: true)
        #expect(fresh.window.turns.flatMap { $0.entries.map(\.item) } == [.agentMessage(id: "reply", text: "current")])
    }

    private func invalidate(_ service: GatewayHistoryService, with invalidation: Invalidation) async {
        switch invalidation {
        case .thread: await service.invalidate(threadID: "held")
        case .all: await service.invalidateAll()
        case .evicted:
            for index in 0..<65 { await service.invalidate(threadID: "unrelated-\(index)") }
        }
    }
}

private actor EntryPointFenceGateway: CodexHistoryGateway {
    let historyHostID = "host"
    private var holdsHeader = false
    private var heldHeader: CheckedContinuation<Void, Never>?
    private var headerArrival: CheckedContinuation<Void, Never>?
    private(set) var itemReads = 0

    func holdHeader() { holdsHeader = true }
    func waitForHeader() async {
        guard heldHeader == nil else { return }
        await withCheckedContinuation { headerArrival = $0 }
    }
    func releaseHeader() {
        holdsHeader = false
        heldHeader?.resume()
        heldHeader = nil
    }

    func historyPageData(method: String, params: JSONValue) throws -> Data {
        if method == "thread/items/list" {
            itemReads += 1
            return try JSONEncoder().encode(EntryPointFenceEnvelope(result: CodexAppServerV2.ThreadItemsListResponse(
                data: [.init(turnId: "turn", item: .agentMessage(id: "reply", text: "current"), startedAtOrdinal: 1, isComplete: true)],
                nextCursor: nil, backwardsCursor: nil)))
        }
        guard method == "thread/turns/list" else { throw GatewayClient.ClientError.invalidMessage }
        return try JSONEncoder().encode(EntryPointFenceEnvelope(result: CodexAppServerV2.ThreadTurnsListResponse(
            data: [.init(id: "turn", items: [], startedAt: 1, completedAt: 2, status: .completed, error: nil)],
            nextCursor: nil, backwardsCursor: nil)))
    }

    func listThreads(limit: Int, cursor: String?, useStateDBOnly: Bool) throws -> CodexAppServerV2.ThreadListResponse {
        throw GatewayClient.ClientError.invalidMessage
    }
    func listClaudeThreads(limit: Int, cursor: String?) throws -> CodexAppServerV2.ThreadListResponse { throw GatewayClient.ClientError.invalidMessage }
    func readThread(threadID: String, includeTurns: Bool) async -> CodexAppServerV2.ThreadReadResponse {
        if holdsHeader {
            await withCheckedContinuation { heldHeader = $0; headerArrival?.resume(); headerArrival = nil }
        }
        return .init(thread: .historyFixture(id: threadID))
    }
}

private nonisolated struct EntryPointFenceEnvelope<Value: Encodable>: Encodable { let result: Value }
