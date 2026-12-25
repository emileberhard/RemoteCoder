import Foundation
import Testing
@testable import RemoteCoderCore

struct ReplyDeltaTests {
    private struct Fixture: Decodable {
        struct Read: Decodable {
            let id: Int64
            let result: String
            let frame: String
        }
        let reads: [Read]
    }

    private let reads: [Fixture.Read]

    init() throws {
        reads = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data(at: "replies/deltas.json")).reads
    }

    @Test func eachReadRebuildsTheExactResultFromTheOneBefore() async throws {
        var base = ReplyBase.none
        for read in reads {
            let resolved = try #require(try await ReplyDelta.resolve(Data(read.frame.utf8), id: read.id, from: base))
            #expect(resolved.base.result == Data(read.result.utf8))
            let frame = try JSONDecoder().decode(JSONValue.self, from: resolved.frame)
            #expect(frame.objectValue?["id"] == .number(Double(read.id)))
            #expect(try frame.objectValue?["result"] == JSONDecoder().decode(JSONValue.self, from: Data(read.result.utf8)))
            base = resolved.base
        }
    }

    @Test func aDeltaThatArrivesAfterItsReadWasCancelledStaysAnOrdinaryReply() async throws {
        let late = try #require(reads.last)
        let frame = try await GatewayFrameDecoder.decode(Data(late.frame.utf8), rawResponseIDs: [])
        guard case .rawResponse(let id, _) = frame else { Issue.record("Expected a raw reply"); return }
        #expect(id == late.id)
    }

    @Test func aDeltaThatDoesNotFitTheKeptReplyFails() async throws {
        let changed = try #require(reads.last)
        await #expect(throws: GatewayClient.ClientError.self) {
            try await ReplyDelta.resolve(Data(changed.frame.utf8), id: changed.id, from: .none)
        }
        #expect(try await ReplyDelta.resolve(Data(#"{"id":1,"result":{}}"#.utf8), id: 1, from: .none) == nil)
    }

    @Test func theLeastRecentRepliesMakeRoomAndTheKnownRevisionDoesNotSplitOne() throws {
        let keys = try (0..<5).map { index in
            try #require(ReplyKey(method: "thread/items/list", params: .object(["threadId": .string("\(index)")])))
        }
        var bases = ReplyBases()
        for key in keys { bases.store(ReplyBase(result: Data(count: 2 << 20), chunks: "table"), for: key) }
        #expect(keys.map { bases[$0].chunks } == ["", "table", "table", "table", "table"])
        bases.remove(keys[1])
        #expect(bases[keys[1]].result.isEmpty)
        #expect(ReplyKey(method: "turn/start", params: nil) == nil)
        #expect(ReplyKey(method: "conversation/metadata/read", params: .object(["knownRevision": .string("a")]))
            == ReplyKey(method: "conversation/metadata/read", params: .object([:])))
    }
}
