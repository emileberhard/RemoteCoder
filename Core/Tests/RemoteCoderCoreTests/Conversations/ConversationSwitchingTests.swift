import Foundation
import Testing
@testable import RemoteCoderCore

struct ConversationSwitchingTests {
    private static func header(threadID: String = "chat-1", revision: Int = 4, provider: String = "claude",
                               mode: String = "gateway", switched: Bool = true) -> String {
        #"{"threadId":"\#(threadID)","cwd":"/work","revision":\#(revision),"#
            + #""selection":{"provider":"\#(provider)","model":"sonnet","effort":"high","route":null,"serviceTier":null,"summary":null},"#
            + #""observationMode":"\#(mode)","switched":\#(switched),"actions":["switch","start","steer","future-action"],"#
            + #""active":{"turnId":"turn-1","provider":"codex","model":"rcjob-mock"}}"#
    }

    private func notification(_ json: String) throws -> ServerNotification {
        let frame = Data(json.utf8)
        let method = try #require(JSONSerialization.jsonObject(with: frame) as? [String: Any])["method"] as? String
        return ServerNotification.decode(method: try #require(method), frame: frame)
    }

    private func decodeHeader(_ json: String) throws -> ConversationSwitchHeader {
        try JSONDecoder().decode(ConversationSwitchHeader.self, from: Data(json.utf8))
    }

    @Test func aChangedHeaderCarriesTheSavedChoiceTheRunningTurnAndOnlyKnownActions() throws {
        guard case .conversationChanged(let header) = try notification(#"{"method":"conversation/changed","params":"# + Self.header() + "}") else {
            Issue.record("Expected conversation/changed"); return
        }
        #expect(header.selection == .init(provider: .claude, model: "sonnet", effort: "high", route: nil, serviceTier: nil, summary: nil))
        #expect(header.actions == [.switchModel, .start, .steer])
        #expect(header.allowsSwitching)
        #expect(header.allows(.queue) == false)
        #expect(header.distinctActiveExecution == .init(turnId: "turn-1", provider: .codex, model: "rcjob-mock"))
    }

    @Test func anUnswitchedHeaderLeavesActionsToItsHarnessAndAThreadlessOneIsRejected() throws {
        let ordinary = try decodeHeader(Self.header(switched: false))
        #expect(ordinary.allows(.queue) == nil)
        #expect(throws: DecodingError.self) { try decodeHeader(Self.header(threadID: "")) }
    }

    @Test func aSaveSendsTheCompleteChoiceWithExplicitNulls() throws {
        let save = ConversationSelectionSave(threadId: "chat-1", requestId: "pick-1", expectedRevision: 4,
            selection: .init(provider: .codex, model: "rcjob-mock", effort: "medium", route: nil, serviceTier: nil, summary: nil))
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(save)) as? [String: Any])
        let selection = try #require(encoded["selection"] as? [String: Any])
        #expect(encoded["expectedRevision"] as? Int == 4)
        #expect(selection["provider"] as? String == "codex")
        #expect(selection["route"] is NSNull)
        #expect(selection["serviceTier"] is NSNull)
        #expect(selection["summary"] is NSNull)
    }

    @Test func aReadyFrameAdvertisesConversationSwitchingUnderCapabilities() throws {
        guard case .daemonReady(let capable) = try notification(#"""
        {"method":"daemon/ready","params":{"notificationEpoch":"e1","notificationSequence":3,"capabilities":{"conversationSwitching":true}}}
        """#), case .daemonReady(let older) = try notification(#"""
        {"method":"daemon/ready","params":{"notificationEpoch":"e1","notificationSequence":3,"conversationSwitching":true}}
        """#) else {
            Issue.record("Expected daemon/ready"); return
        }
        #expect(capable.conversationSwitching)
        #expect(!older.conversationSwitching)
    }

    @Test func theFirstTurnAfterAChangeCarriesItsHarnessAndCoverageLiveAndInHistory() throws {
        let change = TurnSwitch(provider: .codex, model: "rcjob-mock", revision: 5, coverage: .partial)
        guard case .turnStarted(_, let live) = try notification(#"""
        {"method":"turn/started","params":{"threadId":"chat-1","turn":{"id":"turn-2","items":[],"status":"inProgress","rcSwitch":{"provider":"codex","model":"rcjob-mock","revision":5,"coverage":"partial"}}}}
        """#) else {
            Issue.record("Expected turn/started"); return
        }
        let read = try JSONDecoder().decode(CodexAppServerV2.Turn.self, from: Data(#"""
        {"id":"turn-2","items":[],"status":"completed","rcSwitch":{"provider":"codex","model":"rcjob-mock","revision":5,"coverage":"partial"}}
        """#.utf8))
        #expect(live == change)
        #expect(read.rcSwitch == change)
    }

    @MainActor @Test func theDirectoryKeepsTheNewestRevisionAndOnlyFallsBackToThePrefixWithoutAHeader() throws {
        let directory = ConversationSwitchDirectory()
        #expect(directory.accept(try decodeHeader(Self.header(revision: 5, provider: "claude", mode: "gateway"))))
        #expect(!directory.accept(try decodeHeader(Self.header(revision: 4, provider: "codex", mode: "native"))))
        #expect(directory.nextProvider(threadID: "chat-1") == .claude)
        #expect(directory.replaysFromGatewayHistory(threadID: "chat-1"))
        #expect(directory.gatewayObservedSwitchedThreads == ["chat-1"])
        #expect(directory.nextProvider(threadID: "claude_other") == .claude)
        #expect(directory.nextProvider(threadID: "other") == .codex)
        #expect(!directory.replaysFromGatewayHistory(threadID: "other"))

        #expect(directory.accept(try decodeHeader(Self.header(revision: 6, provider: "codex", mode: "native"))))
        #expect(directory.nextProvider(threadID: "chat-1") == .codex)
        #expect(directory.gatewayObservedSwitchedThreads.isEmpty)
    }

    @Test(arguments: [
        ("accepted", "turn-2" as String?, ConversationInputReceipt.Outcome.startedTurn("turn-2")),
        ("recovering", "turn-2", .startedTurn("turn-2")),
        ("delivered", "turn-2", .steered("turn-2")),
        ("claimed", nil, .pending),
        ("sending", nil, .pending),
        ("unknown", nil, .pending),
    ])
    func aReceiptNamesTheTurnOrKeepsReadingTheSameInput(disposition: String, turnID: String?,
                                                         expected: ConversationInputReceipt.Outcome) throws {
        #expect(try receipt(disposition, turnID: turnID).outcome == expected)
    }

    @Test(arguments: ["wait", "skipped", "blocked", "conflict", "notStarted"])
    func aRefusalIsReportedUnsent(disposition: String) throws {
        guard case .notSent = try receipt(disposition, turnID: nil).outcome else {
            Issue.record("\(disposition) must leave the message unsent"); return
        }
    }

    @Test(arguments: ["missing", "brand-new", "accepted"])
    func aLostOrUnnamedSendHoldsTheMessageAsUncertain(disposition: String) throws {
        guard case .uncertain = try receipt(disposition, turnID: nil).outcome else {
            Issue.record("\(disposition) must never be resent blindly"); return
        }
    }

    private func receipt(_ disposition: String, turnID: String?) throws -> ConversationInputReceipt {
        let turn = turnID.map { #","turnId":"\#($0)""# } ?? ""
        return try JSONDecoder().decode(ConversationInputReceipt.self, from: Data(
            #"{"threadId":"chat-1","inputId":"input-1","disposition":"\#(disposition)"\#(turn)}"#.utf8))
    }

    @Test func aChatLinkedRuleAdoptsTheChatAtItsCurrentRevisions() throws {
        let link = try JSONDecoder().decode(AutomationChatLink.self, from: Data(
            #"{"gateway_host":"host-a","thread_id":"chat-1","follow_chat":false,"override":true}"#.utf8))
        let header = try decodeHeader(Self.header(revision: 9))
        let request = link.adoption(of: header, ruleID: "nightly", ruleRevision: 3, requestID: "adopt-1")
        #expect(link.overridesChat && !link.followsChat)
        #expect(request.requestId == "adopt-1")
        #expect(request.data == ["follow_chat": .object([
            "thread_id": .string("chat-1"), "gateway_host": .string("host-a"),
            "revision": .number(9), "rules": .object(["nightly": .number(3)])
        ])])
    }
}
