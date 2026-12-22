import Foundation
import Testing
@testable import RemoteCoderCore

struct GatewayOwnedContractTests {
    @Test func aFleetLiveActivityChangeReachesTheApplicationRouter() {
        let note = GatewayEventFixture.notification(
            method: "daemon/liveActivity/fleet/changed", params: .object(["epoch": .string("e"), "revision": .number(2)]),
            receivedAt: .now
        )
        guard case .fleetLiveActivity = GatewayNotificationRouting.route(note) else {
            Issue.record("Fleet Live Activity change was discarded")
            return
        }
    }

    @Test(arguments: [1, 2, 3])
    func accountDirectoryRequiresTheCurrentSchema(_ schema: Int) throws {
        let data = Data("{\"schemaVersion\":\(schema),\"accounts\":[],\"refreshing\":false,\"retiredClaudeAccountIds\":[]}".utf8)
        if schema == 2 {
            let directory = try JSONDecoder().decode(AccountDirectoryResponse.self, from: data)
            #expect(directory.accounts.isEmpty)
            #expect(directory.retiredClaudeAccountIds.isEmpty)
        } else {
            #expect(throws: AccountServiceError.self) { try JSONDecoder().decode(AccountDirectoryResponse.self, from: data) }
        }
    }

    @Test(arguments: ["externalActivity", "agentOwners"])
    func missingActivityCoverageDoesNotDecodeAsEmpty(_ key: String) throws {
        let original = try #require(JSONSerialization.jsonObject(with: fixture("active-turn-null-start")) as? [String: Any])
        var missing = original
        missing.removeValue(forKey: key)
        let data = try JSONSerialization.data(withJSONObject: missing)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(CodexGatewayDaemon.ActiveTurnsResponse.self, from: data)
        }
    }

    @Test(arguments: [nil, "complete", "unavailable"] as [String?])
    func agentOwnerCoverageAcceptsOlderGateways(_ coverage: String?) throws {
        var payload = try #require(JSONSerialization.jsonObject(with: fixture("active-turn-null-start")) as? [String: Any])
        payload["agentOwnersCoverage"] = coverage
        let data = try JSONSerialization.data(withJSONObject: payload)
        let activity = try JSONDecoder().decode(CodexGatewayDaemon.ActiveTurnsResponse.self, from: data)

        #expect(activity.agentOwnersCoverage?.rawValue == coverage)
        #expect(activity.activeTurns.count == 1)
        #expect(activity.activeTurns.first?.startedAtUnixSeconds == nil)
    }

    @Test func metadataPayloadsRoundTripTheSharedRustFixtures() throws {
        let mutationData = try fixture("metadata-update")
        let mutation = try JSONDecoder().decode(ConversationMetadataMutation.self, from: mutationData)
        #expect(mutation.expectedRevision == 7)
        #expect(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(mutation)) == JSONDecoder().decode(JSONValue.self, from: mutationData))
        let recordData = try fixture("metadata-record")
        let record = try JSONDecoder().decode(ConversationMetadataRecord.self, from: recordData)
        #expect(ConversationMetadata(record).selection == mutation.selection)
        #expect(record.mutationID == mutation.mutationID)
        #expect(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(record)) == JSONDecoder().decode(JSONValue.self, from: recordData))
    }

    private let inlineErrors = ["compaction-delivery-uncertain": Data(#"""
        {"error":{"code":-32003,"message":"Compaction outcome is unknown",
         "data":{"kind":"compactionDeliveryUncertain","retryable":false,"threadId":"thread"}}}
        """#.utf8)]

    @Test(arguments: [
        ("metadata-conflict", GatewayRPCFailure.Kind.metadataConflict, false),
        ("voice-call-ended", .voiceCallEnded, false),
        ("request-capacity", .capacity, true),
        ("compaction-delivery-uncertain", .compactionDeliveryUncertain, false),
        ("turn-not-running", .turnNotRunning(threadID: "thread-1", turnID: "turn-1"), false),
        ("history-cursor-invalid", .historyCursorInvalid, false),
        ("history-page-too-large", .historyPageTooLarge(actualBytes: 33_000_000, limitBytes: 25_165_824), false),
        ("conversation-busy", .conversationBusy(retryAfterMs: 2000), true),
        ("queue-change-uncertain", .queueChangeUncertain, false),
        ("input-delivery-uncertain", .inputDeliveryUncertain, false),
        ("provider-unavailable", .providerUnavailable(provider: .codex, reason: "Codex sign-in needed on mac-mini"), false),
    ])
    func gatewayErrorKindsDecodeFromTheSharedFixtures(_ name: String, _ kind: GatewayRPCFailure.Kind, _ retryable: Bool) throws {
        struct Envelope: Decodable { let error: CodexAppServerV2.JSONRPC.ErrorObject }
        let error = try JSONDecoder().decode(Envelope.self, from: inlineErrors[name] ?? fixture(name)).error
        let failure = try #require(GatewayRPCFailure(code: Int(error.code), message: "A translated message", data: error.data))

        #expect(failure.kind == kind)
        #expect(failure.retryable == retryable)
        #expect(failure.currentMetadata?.serverRevision == (kind == .metadataConflict ? 8 : nil))
        if case .providerUnavailable(_, let reason) = kind { #expect(failure.localizedDescription == reason) }
        #expect(GatewayRPCFailure(code: -32603, message: "voice call already ended by the agent", data: nil) == nil)
    }

    @Test func providerHealthDecodesFromTheSharedFixture() throws {
        let frame = try fixture("provider-health")
        guard case .providerHealthChanged(let health) = ServerNotification.decode(method: "gateway/providerHealth", frame: frame) else {
            Issue.record("Expected gateway/providerHealth"); return
        }
        #expect(health.status(of: .codex) == .fallback(route: "copilot", reason: "Codex subscription sign-in failed"))
        #expect(health.status(of: .claude) == .unavailable(reason: "Claude Code is not signed in on mac-mini"))
    }

    @Test func theActivitySnapshotDecodesItsEpochCoverageAndStartSequence() throws {
        let snapshot = try JSONDecoder().decode(CodexGatewayDaemon.ActiveTurnsResponse.self, from: fixture("coverage"))

        #expect(snapshot.epoch == "6f0f4b1e-2c1a-4f6e-9d55-0a1b2c3d4e5f")
        #expect(snapshot.revision == 2)
        #expect(snapshot.coverage == .init(codex: false, claude: true))
        #expect(snapshot.activeTurns.map(\.startedAtSequence) == [41])
        #expect(snapshot.canConfirmInactivity(for: "claude_thread"))
        #expect(!snapshot.canConfirmInactivity(for: "codex_thread"))
    }

    @Test func aKindThisAppDoesNotKnowStaysAnUnknownFailure() throws {
        let failure = try #require(GatewayRPCFailure(code: -32600, message: "Newer", data: .object([
            "kind": .string("somethingNew"), "retryable": .bool(true)
        ])))
        #expect(failure.kind == .unknown("somethingNew"))
    }

    @Test(arguments: [("historyIdentityPersistence", GatewayWarning.Kind.historyIdentityPersistence),
                      ("claudeUnrecognizedModel", .claudeUnrecognizedModel), ("contextCompaction", .contextCompaction)])
    func threadWarningReachesTheApplicationRouter(wire: String, kind: GatewayWarning.Kind) throws {
        let note = GatewayEventFixture.notification(method: "gateway/warning", params: .object([
            "kind": .string(wire), "threadId": .string("claude_fixture"),
            "message": .string("History identity could not be saved.")
        ]), receivedAt: .now)
        guard case .warning(let warning) = GatewayNotificationRouting.route(note) else {
            Issue.record("The warning was discarded"); return
        }
        #expect(warning.threadId == "claude_fixture")
        #expect(warning.kind == kind)
    }

    @Test(arguments: [42, nil] as [UInt64?])
    func aMalformedItemStillReachesTheTurnWithItsSequence(sequence: UInt64?) throws {
        let note = GatewayEventFixture.notification(method: "item/completed", params: .object([
            "threadId": .string("thread-1"), "turnId": .string("turn-1"),
            "item": .object(["type": .string("agentMessage"), "id": .string("a")]),
        ]), sequence: sequence)
        guard case .turnEvent(let event) = try #require(GatewayNotificationRouting.route(note)) else {
            Issue.record("A malformed item was not routed to its turn"); return
        }
        #expect(event.item == nil)
        #expect(event.turnID == "turn-1")
        #expect(event.sequence == sequence)
    }

    private func fixture(_ name: String) throws -> Data {
        try ProtocolFixtures.data(named: name)
    }
}
