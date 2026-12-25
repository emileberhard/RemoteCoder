import Foundation
import Testing
@testable import RemoteCoder

@MainActor
@Suite(.serialized)
struct ChatSettingsTests {
    @Test func incomingReadCannotPublishOldOffAfterFastEditAndNavigation() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let astra = try CodexModelFixtures.option(CodexModelFixtures.astraID)
        var thread = try fixture.thread("incoming-race", updatedAt: 100)
        thread.model = astra.id
        thread.extra = .init(serviceTier: nil)
        let saved = ConversationMetadata(sessionID: thread.id, modelID: astra.id,
            reasoningSelectionID: "automatic", fastModeEnabled: true, source: .selection, updatedAt: .now)
        try await ConversationMetadataStore(hostID: fixture.mini.id, storage: fixture.temporaryStorage.storage)
            .save(.init(acknowledged: [thread.id: saved]))
        model.setActiveSessionID(thread.id)
        model.restorePicker(from: thread, saved: saved)
        let callID = UUID()
        let push = AgentCallPush(callId: callID, hostId: fixture.mini.id,
            expiresAt: Date.now.addingTimeInterval(60).timeIntervalSince1970)
        let status = AgentCallStatus(callId: callID, conversationThreadId: thread.id,
            provider: "codex", state: .ringing, expiresAt: push.expiresAt,
            cwd: "/repo", model: astra.id, effort: "medium")
        let context = try status.voiceContext(for: push, at: .now)
        let suspended = SuspendedIncomingThreadRead()
        let read = Task {
            await model.readIncomingVoiceSettings(context, using: model.target.gatewayClient,
                ownsCall: { true }, readThread: { _ in try await suspended.read() }).context
        }
        await suspended.waitUntilStarted()
        model.selectSpeed(.fast, for: thread.id)
        model.setActiveSessionID("other-thread")
        #expect(await waitUntil { !model.isUpdatingSettings(for: thread.id) })
        await suspended.complete(with: .init(thread))
        let result = await read.value
        #expect(result.fastModeSelection == nil)
        #expect(result.speedState.remembered == .fast)
    }

    @Test func offscreenIncomingObservationDuringReadKeepsRememberedFastChoice() async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let spark = try CodexModelFixtures.option(CodexModelFixtures.sparkID)
        var thread = try fixture.thread("offscreen-incoming", updatedAt: 100)
        thread.model = spark.id
        thread.extra = .init(serviceTier: nil)
        try await ConversationMetadataStore(hostID: fixture.mini.id, storage: fixture.temporaryStorage.storage).save(.init(acknowledged: [
            thread.id: ConversationMetadata(sessionID: thread.id, modelID: spark.id,
                reasoningSelectionID: "automatic", fastModeEnabled: true, source: .selection, updatedAt: .now)
        ]))
        let model = try #require(fixture.workspace.selectedScreen)
        let controller = model.target.realtimeVoice
        let callID = UUID()
        defer { controller.clearIncomingSettingsOwner(callID: callID) }
        let push = AgentCallPush(callId: callID, hostId: fixture.mini.id,
            expiresAt: Date.now.addingTimeInterval(60).timeIntervalSince1970)
        let status = AgentCallStatus(callId: callID, conversationThreadId: thread.id,
            provider: "codex", state: .ringing, expiresAt: push.expiresAt,
            cwd: "/repo", model: spark.id, effort: "medium")
        model.setActiveSessionID("other-thread")
        controller.bindIncomingSettingsOwner(push: push, model: model.target, deviceID: "test")
        let context = try status.voiceContext(for: push, at: .now)
        let suspended = SuspendedIncomingThreadRead()
        let preparation = Task {
            await controller.prepareIncomingConversationContext(context, using: model.target,
                gateway: model.target.gatewayClient, readThread: { _ in try await suspended.read() })
        }
        await suspended.waitUntilStarted()
        await model.target.apply(gatewayEvent: try settingsEvent(threadID: thread.id, model: spark.id,
            effort: "high", tier: nil))
        await suspended.complete(with: .init(thread))
        let prepared = await preparation.value
        let published = controller.publishConversationContext(prepared)
        #expect(published.fastModeSelection == false)
        #expect(published.effort == "high")
        #expect(published.speedState.remembered == .fast)
        #expect(controller.conversationContext?.speedState.remembered == .fast)
    }

    @Test(arguments: [
        ("{}", true), ("{\"serviceTier\":\"flex\"}", nil), ("{\"serviceTier\":\"default\"}", false), ("{\"serviceTier\":null}", false),
    ] as [(String, Bool?)])
    func incomingReadOnlySupersedesRingingChoiceWhenTierWasReported(extraJSON: String, fastMode: Bool?) async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let controller = model.target.realtimeVoice
        let astra = try CodexModelFixtures.option(CodexModelFixtures.astraID)
        let sol = try CodexModelFixtures.option(CodexModelFixtures.solID)
        var thread = try fixture.thread("incoming-tier-coverage", updatedAt: 100)
        thread.model = sol.id
        thread.reasoningEffort = .high
        thread.extra = try JSONDecoder().decode(CodexAppServerV2.ThreadExtra.self, from: Data(extraJSON.utf8))
        let callID = UUID()
        defer { controller.clearIncomingSettingsOwner(callID: callID) }
        let push = AgentCallPush(callId: callID, hostId: fixture.mini.id,
            expiresAt: Date.now.addingTimeInterval(60).timeIntervalSince1970)
        let status = AgentCallStatus(callId: callID, conversationThreadId: thread.id,
            provider: "codex", state: .ringing, expiresAt: push.expiresAt,
            cwd: "/repo", model: astra.id, effort: "medium")
        model.setActiveSessionID(thread.id)
        controller.bindIncomingSettingsOwner(push: push, model: model.target, deviceID: "test")
        controller.applyConversationSettings(ConversationSettingsUpdate(threadID: thread.id,
            model: astra, reasoning: .effort(.medium), speedState: .selection(.fast)),
            hostID: model.hostID)
        model.setActiveSessionID("other-thread")
        let context = try status.voiceContext(for: push, at: .now)
        let readResponse = CodexAppServerV2.ThreadReadResponse(thread)
        let prepared = await controller.prepareIncomingConversationContext(context, using: model.target,
            gateway: model.target.gatewayClient, readThread: { _ in readResponse })
        let published = controller.publishConversationContext(prepared)
        #expect(published.model == sol.id)
        #expect(published.effort == "high")
        #expect(published.fastModeSelection == fastMode)
        let answerRevision = try #require(controller.incomingSettingsRevision(for: published,
            hostID: model.hostID))
        let answered = controller.publishIncomingAnswerContext(published,
            model: sol.id, effort: "xhigh", settingsGeneration: answerRevision)
        #expect(answered.model == sol.id)
        #expect(answered.effort == "xhigh")
        #expect(answered.fastModeSelection == fastMode)
    }

    @Test(arguments: [false, true])
    func claudeIncomingReadAndAnswerReplaceOnlyOlderEditsWithoutATier(newerEditDuringAnswer: Bool) async throws {
        let fixture = await WorkspaceFixture()
        await fixture.restoreCachedModels()
        defer { fixture.workspace.teardown(); await fixture.cleanUp() }
        let model = try #require(fixture.workspace.selectedScreen)
        let controller = model.target.realtimeVoice
        let fable = try #require(ClaudeModelCatalog.model(for: ClaudeModelCatalog.fableModelID))
        let opus = try #require(ClaudeModelCatalog.model(for: ClaudeModelCatalog.opusModelID))
        var thread = try fixture.thread("claude_incoming-settings", updatedAt: 100)
        thread.model = opus.id
        thread.reasoningEffort = .high
        let callID = UUID()
        defer { controller.clearIncomingSettingsOwner(callID: callID) }
        let push = AgentCallPush(callId: callID, hostId: fixture.mini.id,
            expiresAt: Date.now.addingTimeInterval(60).timeIntervalSince1970)
        let status = AgentCallStatus(callId: callID, conversationThreadId: thread.id,
            provider: "claude", state: .ringing, expiresAt: push.expiresAt,
            cwd: "/repo", model: fable.id, effort: "medium")
        model.setActiveSessionID(thread.id)
        controller.bindIncomingSettingsOwner(push: push, model: model.target, deviceID: "test")
        controller.applyConversationSettings(ConversationSettingsUpdate(threadID: thread.id,
            model: fable, reasoning: .effort(.xhigh), speedState: .readback(nil, remembered: nil)),
            hostID: model.hostID)
        model.setActiveSessionID("other-thread")
        let context = try status.voiceContext(for: push, at: .now)
        let readResponse = CodexAppServerV2.ThreadReadResponse(thread)
        let prepared = await controller.prepareIncomingConversationContext(context, using: model.target,
            gateway: model.target.gatewayClient, readThread: { _ in readResponse })
        let published = controller.publishConversationContext(prepared)
        #expect(published.model == opus.id)
        #expect(published.effort == "high")
        #expect(published.fastModeSelection == nil)
        let answerRevision = try #require(controller.incomingSettingsRevision(for: published,
            hostID: model.hostID))
        if newerEditDuringAnswer {
            controller.applyConversationSettings(ConversationSettingsUpdate(threadID: thread.id,
                model: fable, reasoning: .effort(.max), speedState: .readback(nil, remembered: nil)),
                hostID: model.hostID)
        }
        let answered = controller.publishIncomingAnswerContext(published,
            model: opus.id, effort: "low", settingsGeneration: answerRevision)
        #expect(answered.model == (newerEditDuringAnswer ? fable.id : opus.id))
        #expect(answered.effort == (newerEditDuringAnswer ? "max" : "low"))
        #expect(answered.fastModeSelection == nil)
    }

    private func settingsEvent(threadID: String, model: String, effort: String,
                               tier: String?) throws -> RoutedGatewayEvent {
        try #require(GatewayNotificationRouting.route(GatewayEventFixture.notification(
            method: "thread/settings/updated", params: .object([
                "threadId": .string(threadID), "threadSettings": .object([
                    "model": .string(model), "effort": .string(effort),
                    "serviceTier": tier.map(JSONValue.string) ?? .null,
                ]),
            ]), receivedAt: .now, sequence: nil
        )))
    }

    private func freshVoiceGateway(effort: String?, tier: String?) async throws -> FakeGatewayServer {
        let gateway = try FakeGatewayServer(threadID: "voice-thread", model: CodexModelFixtures.solID)
        await gateway.serveHistory([])
        await gateway.serveThreadSettings(model: CodexModelFixtures.solID, effort: effort)
        await gateway.serveThreadTier(tier)
        try await gateway.serveModels(CodexModelFixtures.models())
        return gateway
    }

    private func freshVoiceScreen(_ fixture: WorkspaceFixture, fastMode: Bool) async throws -> ChatScreenModel {
        let screen = try #require(fixture.workspace.selectedScreen)
        await screen.target.prepareIfNeeded()
        await screen.target.refreshCodexModels()
        screen.selectModel(try CodexModelFixtures.option(CodexModelFixtures.solID), for: nil)
        screen.selectReasoning(.effort(.medium), for: nil)
        screen.selectSpeed(ConversationSpeed(accelerated: fastMode), for: nil)
        screen.selectWorkingDirectory("/repo")
        return screen
    }

    @Test(arguments: [(true, "priority"), (false, nil)] as [(Bool, String?)])
    func voiceThreadStartedWithTheSelectedSettingsNeedsNoSettingsUpdate(fastMode: Bool, tier: String?) async throws {
        let gateway = try await freshVoiceGateway(effort: "medium", tier: tier)
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try await freshVoiceScreen(fixture, fastMode: fastMode)

        let context = try await screen.prepareRealtimeVoiceConversation()

        #expect(context.threadID == "voice-thread")
        #expect(context.model == CodexModelFixtures.solID)
        #expect(context.effort == "medium")
        #expect(context.fastModeSelection == fastMode)
        let start = try #require(await gateway.requests("thread/start").first?.objectValue)
        #expect(start["config"] == .object([
            "model_reasoning_effort": .string("medium"), "model_reasoning_summary": .string("detailed"),
        ]))
        #expect(await gateway.requests("conversation/settings/update").isEmpty)
        let saved = try #require(await screen.target.metadataService.metadata(for: "voice-thread"))
        #expect(saved.modelID == CodexModelFixtures.solID)
        #expect(saved.reasoningSelectionID == "effort-medium")
        #expect(saved.fastModeEnabled == fastMode)
        #expect(saved.source == .selection)
    }

    @Test func selectionChangedWhileTheVoiceThreadStartsGoesThroughTheSettingsQueue() async throws {
        let gateway = try await freshVoiceGateway(effort: "medium", tier: "priority")
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try await freshVoiceScreen(fixture, fastMode: true)
        await gateway.holdThreadStart()

        let preparation = Task { try await screen.prepareRealtimeVoiceConversation() }
        await gateway.waitForHeldThreadStart()
        screen.selectReasoning(.effort(.high), for: nil)
        screen.selectSpeed(.standard, for: nil)
        await gateway.releaseHeldThreadStart()
        let context = try await preparation.value

        #expect(context.effort == "high")
        #expect(context.fastModeSelection == false)
        let updates = await gateway.requests("conversation/settings/update")
        #expect(updates.count == 1)
        let update = try #require(updates.first?.objectValue)
        #expect(update["threadId"] == .string("voice-thread"))
        #expect(update["effort"] == .string("high"))
        #expect(update["serviceTier"] == .null)
        let saved = try #require(await screen.target.metadataService.metadata(for: "voice-thread"))
        #expect(saved.reasoningSelectionID == "effort-high")
        #expect(saved.fastModeEnabled == false)
    }

    @Test func voiceThreadReadbackThatDiffersFromTheSelectionAppliesTheSettingsUpdate() async throws {
        let gateway = try await freshVoiceGateway(effort: "xhigh", tier: "priority")
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try await freshVoiceScreen(fixture, fastMode: true)

        let context = try await screen.prepareRealtimeVoiceConversation()

        #expect(context.effort == "medium")
        let updates = await gateway.requests("conversation/settings/update")
        #expect(updates.count == 1)
        let update = try #require(updates.first?.objectValue)
        #expect(update["effort"] == .string("medium"))
        #expect(update["serviceTier"] == .string("fast"))
    }

    @Test(arguments: [["Hello from the server", "Server reply"], []] as [[String]])
    func resumedVoiceCallWithNoLoadedMessagesStartsFromTheThreadsTail(serverMessages: [String]) async throws {
        let gateway = try await freshVoiceGateway(effort: "medium", tier: nil)
        await gateway.serveHistory(serverMessages.enumerated().map { index, text in
            .init(turnId: "t0", item: .agentMessage(id: "m\(index)", text: text),
                  startedAtOrdinal: Int64(index), isComplete: true)
        })
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try await freshVoiceScreen(fixture, fastMode: false)
        screen.setActiveSessionID("voice-thread")

        let context = try await screen.prepareRealtimeVoiceConversation()

        #expect(context.threadID == "voice-thread")
        #expect(!context.isProvisionalThread)
        #expect(context.history.map(\.text) == serverMessages)
        #expect(await gateway.tailReads == 1)
        #expect(await gateway.requests("thread/start").isEmpty)
    }

    @Test func resumedVoiceCallFailsWhenTheThreadsTailCannotBeRead() async throws {
        let gateway = try await freshVoiceGateway(effort: "medium", tier: nil)
        await gateway.failTailReads(true)
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try await freshVoiceScreen(fixture, fastMode: false)
        screen.setActiveSessionID("voice-thread")

        await #expect(throws: (any Error).self) { try await screen.prepareRealtimeVoiceConversation() }
        #expect(screen.activeSessionID == "voice-thread")
    }
}

private actor SuspendedIncomingThreadRead {
    private var started: CheckedContinuation<Void, Never>?
    private var response: CheckedContinuation<CodexAppServerV2.ThreadReadResponse, any Error>?

    func read() async throws -> CodexAppServerV2.ThreadReadResponse {
        try await withCheckedThrowingContinuation { continuation in
            response = continuation
            started?.resume()
            started = nil
        }
    }

    func waitUntilStarted() async {
        if response != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func complete(with value: CodexAppServerV2.ThreadReadResponse) {
        response?.resume(returning: value)
        response = nil
    }
}
