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

    @Test(arguments: [false, true])
    func coldOpenNegotiatesSwitchingBeforeTheEventPumpStarts(supported: Bool) async throws {
        let socket = try DeviceToolSocketFixture(declarationReply: .accepted)
        if supported { await socket.advertiseSwitching() }
        await socket.setResult(try JSONDecoder().decode(JSONValue.self, from: Data(Self.header().utf8)),
                               method: "conversation/resolve")
        let port = try await socket.start()
        let client = GatewayClient(config: .init(url: try #require(URL(string: "ws://127.0.0.1:\(port)")),
            authToken: "fixture", hostLabel: "Fixture"), routes: nil)
        defer { await client.retire(); await socket.stop() }
        let resolved = try await client.resolveConversationIfSupported(threadID: "chat-1")
        #expect(resolved?.selection.provider == (supported ? AgentProvider.claude : nil))
        let requests = await socket.recordedRequests.filter { $0.method == "conversation/resolve" }
        #expect(requests.count == (supported ? 1 : 0))
    }

    @MainActor @Test func aSwitchedChatForksAtTurnsOnlyWhenTheGatewayAdvertisesFork() throws {
        let directory = ConversationSwitchDirectory()
        #expect(!directory.forksAtTurnBoundaries(threadID: "antigravity_chat"))
        #expect(directory.forksAtTurnBoundaries(threadID: "codex-chat"))
        let forking = Self.header(threadID: "antigravity_chat", provider: "codex")
            .replacingOccurrences(of: #""switch","#, with: #""switch","fork","#)
        #expect(directory.accept(try decodeHeader(forking), authoritative: true))
        #expect(directory.forksAtTurnBoundaries(threadID: "antigravity_chat"))
        #expect(directory.accept(try decodeHeader(Self.header(threadID: "codex-chat", provider: "antigravity")), authoritative: true))
        #expect(!directory.forksAtTurnBoundaries(threadID: "codex-chat"))
    }

    @Test func missingHistoryAppearsAsAStatusInsteadOfAnAgentReply() throws {
        let item = try JSONDecoder().decode(CodexAppServerV2.ThreadItem.self,
            from: Data(#"{"type":"rcHistoryUnavailable","id":"gap-1"}"#.utf8))
        let event = ConversationItemPresentation.event(jobID: "turn", sequence: 0, timestamp: nil, item: item)
        #expect(event?.kind == .status)
        #expect(event?.title == "This part of the chat is unavailable.")
    }

    @Test func aRunningTurnOnAnotherEffortIsItsOwnChoice() throws {
        let running = Self.header().replacingOccurrences(of: #""provider":"codex","model":"rcjob-mock"}"#,
                                                          with: #""provider":"claude","model":"sonnet","effort":"low"}"#)
        let header = try decodeHeader(running)
        #expect(header.active?.effort == "low")
        #expect(header.distinctActiveExecution?.effort == "low")
        let unknownEffort = try decodeHeader(running.replacingOccurrences(of: #""effort":"low"}"#, with: #""effort":null}"#))
        #expect(unknownEffort.distinctActiveExecution == nil)
        let unsavedEffort = try decodeHeader(running.replacingOccurrences(of: #""model":"sonnet","effort":"high""#,
                                                                          with: #""model":"sonnet","effort":null"#))
        #expect(unsavedEffort.distinctActiveExecution == nil)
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
        #expect(header.selection == .init(provider: .claude, model: "sonnet", effort: "high", serviceTier: nil, summary: nil))
        #expect(header.actions == [.switchModel, .start, .steer])
        #expect(header.allowsSwitching)
        #expect(header.allows(.queue) == false)
        #expect(header.distinctActiveExecution == .init(turnId: "turn-1", provider: .codex, model: "rcjob-mock", effort: nil))
    }

    @Test func anUnswitchedHeaderLeavesListedActionsToItsHarnessAndAThreadlessOneIsRejected() throws {
        let ordinary = try decodeHeader(Self.header(switched: false))
        #expect(ordinary.allows(.steer) == nil)
        #expect(ordinary.allows(.fork) == false)
        #expect(ordinary.allows(.voice) == false)
        #expect(throws: DecodingError.self) { try decodeHeader(Self.header(threadID: "")) }
    }

    @Test func coverageNamesTheSelectedAndStillRunningHarnesses() throws {
        #expect(try decodeHeader(Self.header()).coverageHarnesses == [.claude, .codex])
    }

    @Test func aSaveSendsTheCompleteChoiceAndLeavesTheInferenceRouteToTheGateway() throws {
        let save = ConversationSelectionSave(threadId: "chat-1", requestId: "pick-1", expectedRevision: 4,
            selection: .init(provider: .codex, model: "rcjob-mock", effort: "medium", serviceTier: nil, summary: nil))
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(save)) as? [String: Any])
        let selection = try #require(encoded["selection"] as? [String: Any])
        #expect(encoded["expectedRevision"] as? Int == 4)
        #expect(selection["provider"] as? String == "codex")
        #expect(selection["route"] == nil)
        #expect(selection["serviceTier"] is NSNull)
        #expect(selection["summary"] is NSNull)
    }

    @MainActor @Test func aSavedCopilotChoiceIsReadBackFromTheModelListWithItsProvider() async throws {
        let defaults = try #require(UserDefaults(suiteName: "ConversationSwitchingTests.\(UUID())"))
        var relay = CodexModelFixtures.wireModel("copilot/gpt-6.2-sol", name: "GPT-6.2 Sol", efforts: ["low", "medium", "high"])
        relay["modelProvider"] = "copilot"
        relay["modelProviderName"] = "Copilot"
        let models = try CodexModelFixtures.models(CodexModelFixtures.wireModels() + [relay])
        let service = CodexModelCatalogService(directory: .temporaryDirectory.appending(path: UUID().uuidString)) { _ in
            CodexAppServerV2.ModelListResponse(data: models, nextCursor: nil)
        }
        await service.refresh()
        let catalog = TargetModelCatalog(service: service, preferences: ModelPickerPreferences(defaults: defaults), defaults: defaults)
        let picked = try #require(catalog.service.catalog?.entry(for: "copilot/gpt-6.2-sol")?.option)
        let current = try decodeHeader(Self.header()).selection
        let update = ConversationSettingsUpdate(threadID: "chat-1", model: picked, reasoning: .effort(.high), speedState: .selection(nil))
        let saved = ConversationSwitchHeader.Selection(update, model: picked, replacing: current)
        let readBack = catalog.option(id: saved.model, provider: saved.provider, modelProvider: nil, effort: saved.effort,
                                      reportedSpeed: saved.speed)
        #expect(readBack == picked)
        #expect(readBack?.modelProvider?.id == "copilot")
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
        #expect(directory.accept(try decodeHeader(Self.header(revision: 5, provider: "claude", mode: "gateway")), authoritative: false))
        #expect(!directory.accept(try decodeHeader(Self.header(revision: 4, provider: "codex", mode: "native")), authoritative: true))
        #expect(directory.nextProvider(threadID: "chat-1") == .claude)
        #expect(directory.replaysFromGatewayHistory(threadID: "chat-1"))
        #expect(directory.observationModes == ["chat-1": .gateway])
        #expect(directory.nextProvider(threadID: "claude_other") == .claude)
        #expect(directory.nextProvider(threadID: "other") == .codex)
        #expect(!directory.replaysFromGatewayHistory(threadID: "other"))

        #expect(directory.accept(try decodeHeader(Self.header(revision: 6, provider: "codex", mode: "native")), authoritative: false))
        #expect(directory.nextProvider(threadID: "chat-1") == .codex)
        #expect(directory.observationModes == ["chat-1": .native])
    }

    @MainActor @Test func onlyAnAuthoritativeReadReplacesAnExecutionThatChangedWithoutARevision() throws {
        let directory = ConversationSwitchDirectory()
        let running = try decodeHeader(Self.header(revision: 5))
        let settled = try decodeHeader(Self.header(revision: 5).replacingOccurrences(
            of: #""active":{"turnId":"turn-1","provider":"codex","model":"rcjob-mock"}"#, with: #""active":null"#))
        #expect(directory.accept(running, authoritative: false))
        #expect(!directory.accept(settled, authoritative: false))
        #expect(directory.header(for: "chat-1")?.active != nil)
        #expect(directory.accept(settled, authoritative: true))
        #expect(directory.header(for: "chat-1")?.active == nil)
        #expect(!directory.accept(settled, authoritative: true))
        #expect(directory.coverageHarnesses(threadID: "chat-1") == [.claude])
    }

    @Test func reconnectCursorsResumeEachChatAndTheGatewayNamesTheChatsToReload() throws {
        let resume = ContentSubscriptionResume(epoch: "e1", afterSequence: 41)
        #expect(resume.cursors(for: ["chat-b", "chat-a"]) == [
            .object(["threadId": .string("chat-a"), "epoch": .string("e1"), "afterSequence": .number(41)]),
            .object(["threadId": .string("chat-b"), "epoch": .string("e1"), "afterSequence": .number(41)]),
        ])
        let response = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {"subscriptions":[{"threadId":"chat-a","epoch":"e2","watermark":90,"resyncRequired":true},
                          {"threadId":"chat-b","epoch":"e2","watermark":90,"resyncRequired":false}]}
        """#.utf8))
        #expect(ContentSubscriptionResume.resyncRequired(in: response) == ["chat-a"])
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

    @Test func aSteerClaimedWithATurnIsStillPendingAndAnInactiveUnknownIsNeverResent() throws {
        #expect(try receipt("claimed", turnID: "turn-2").outcome == .pending)
        guard case .uncertain = try receipt("unknown", turnID: nil, reason: "inactiveUnknown").outcome else {
            Issue.record("An inactive chat's unresolved input must not be resent"); return
        }
    }

    @Test(arguments: [
        ("wait", "busy", ConversationInputReceipt.Outcome.notSent("The chat was busy, so this message wasn't sent.")),
        ("conflict", "revisionChanged", .notSent("The chat's model changed, so this message wasn't sent.")),
        ("blocked", "legacySelectionIncompatible: the conversation no longer runs the rule's original harness",
         .notSent("The gateway didn't send this message.")),
        ("notStarted", "{\"code\":-32603}", .notSent("The gateway didn't send this message.")),
        ("missing", "noEvidence", .uncertain("The gateway has no record of this message yet.")),
        ("exploded", "anything", .uncertain("The gateway couldn't confirm whether this message was sent.")),
    ])
    func anOlderGatewaysReasonCodeNeverReachesTheUser(disposition: String, reason: String,
                                                       expected: ConversationInputReceipt.Outcome) throws {
        #expect(try receipt(disposition, turnID: nil, reason: reason).outcome == expected)
    }

    @Test func theGatewaysOwnExplanationReplacesTheLocalOne() throws {
        let message = "Another device changed this chat's model. Send again to use the new one."
        #expect(try receipt("conflict", turnID: nil, reason: "revisionChanged", message: message).outcome == .notSent(message))
        #expect(try receipt("missing", turnID: nil, message: "Still checking.").outcome == .uncertain("Still checking."))
        #expect(try receipt("wait", turnID: nil, reason: "busy", message: " ").outcome
            == .notSent("The chat was busy, so this message wasn't sent."))
    }

    @Test func unavailableEvidenceHoldsTheMessageUncertainAndRefusesLaterOnes() throws {
        let held = "The gateway can't check whether your earlier message started."
        #expect(try receipt("unknown", turnID: nil, reason: "evidenceUnavailable", message: held).outcome == .uncertain(held))
        #expect(try receipt("unknown", turnID: nil, reason: "evidenceUnavailable").outcome
            == .uncertain("The gateway can't confirm this message yet, so it's holding later messages."))
        #expect(try receipt("wait", turnID: nil, reason: "evidenceUnavailable").outcome
            == .notSent("An earlier message is still unconfirmed, so this one wasn't sent."))
    }

    @Test func aHeaderCarriesTheGatewaysHoldExplanationAndToleratesAMalformedOne() throws {
        let hold = #","inputHold":{"inputId":"input-1","reason":"evidenceUnavailable","message":"Later messages wait."}}"#
        let held = try decodeHeader(String(Self.header().dropLast()) + hold)
        #expect(held.inputHold == ConversationSwitchHeader.InputHold(message: "Later messages wait."))
        let reencoded = try JSONDecoder().decode(ConversationSwitchHeader.self, from: JSONEncoder().encode(held))
        #expect(reencoded == held)
        #expect(try decodeHeader(Self.header()).inputHold == nil)
        let malformed = try decodeHeader(String(Self.header().dropLast()) + #","inputHold":{"inputId":"input-1"}}"#)
        #expect(malformed.inputHold == nil)
        #expect(malformed.selection.provider == .claude)
    }

    private func receipt(_ disposition: String, turnID: String?, reason: String? = nil,
                         message: String? = nil) throws -> ConversationInputReceipt {
        var fields: [String: String] = ["threadId": "chat-1", "inputId": "input-1", "disposition": disposition]
        fields["turnId"] = turnID
        fields["reason"] = reason
        fields["message"] = message
        return try JSONDecoder().decode(ConversationInputReceipt.self, from: JSONEncoder().encode(fields))
    }

    private static let chat = #"{"gateway_host":"host-a","thread_id":"chat-1","follow_chat":false,"override":true}"#

    private func rule(_ id: String, revision: Int, chat: String = Self.chat) throws -> AutomationSummary {
        try JSONDecoder().decode(AutomationSummary.self, from: Data(
            #"{"id":"\#(id)","revision":\#(revision),"enabled":true,"chat":\#(chat)}"#.utf8))
    }

    @Test func aGroupAdoptionSendsTheWholeEnvelopeKeyedByThePrimaryRule() throws {
        let link = try JSONDecoder().decode(AutomationChatLink.self, from: Data(Self.chat.utf8))
        let rules = [try rule("nightly", revision: 3), try rule("weekly", revision: 7),
                     try rule("other", revision: 1, chat: #"{"gateway_host":"host-b","thread_id":"chat-1","override":true}"#),
                     try rule("follower", revision: 2, chat: #"{"gateway_host":"host-a","thread_id":"chat-1","follow_chat":true}"#),
                     try rule("legacy", revision: 5, chat: #"{"gateway_host":"host-a","thread_id":"chat-1","follow_chat":false,"override":false}"#)]
        let adoptable = rules.adoptable(linkedTo: link)
        #expect(link.overridesChat && !link.followsChat)
        #expect(adoptable.map(\.id) == ["nightly", "weekly", "legacy"])
        let request = try #require(AutomationChatLink.adoption(of: try decodeHeader(Self.header(revision: 9)), gatewayHost: "host-a",
                                                               rules: adoptable, requestID: "adopt-1"))
        let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(request))
        #expect(encoded == .object([
            "id": .string("nightly"), "expectedRevision": .number(3), "requestId": .string("adopt-1"),
            "data": .object(["follow_chat": .object([
                "thread_id": .string("chat-1"), "gateway_host": .string("host-a"), "revision": .number(9),
                "rules": .object(["nightly": .number(3), "weekly": .number(7), "legacy": .number(5)])
            ])])
        ]))
        #expect(AutomationChatLink.adoption(of: try decodeHeader(Self.header()), gatewayHost: "host-a", rules: [],
                                            requestID: "adopt-2") == nil)
    }
}
