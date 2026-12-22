import Foundation
import Network
import Observation
import Testing
@testable import RemoteCoderCore

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct StopContinuationTests {
    @Test func unchangedAdmissionPreservesRememberedFastPreferenceWhenTheModelRunsStandard() throws {
        let model = ModelOption.unlisted(id: "standard-model", modelProvider: nil,
            reportedEffort: .high, reportedSpeed: nil)
        let requested = TurnDispatcher.Settings(model: model, reasoning: .effort(.high),
            serviceTier: .clear, speedState: .selection(.fast), workingDirectory: "/tmp", selectionRevision: 1)
        let thread = try ThreadFixture.wire("native", updatedAt: 1, fields: [
            "model": "standard-model", "extra": ["serviceTier": NSNull()]
        ])
        let admitted = requested.admitted(to: thread)
        #expect(admitted.speedState.selection == .standard)
        #expect(admitted.speedState.remembered == .fast)
        let opus = try #require(ClaudeModelCatalog.model(for: "opus"))
        #expect(admitted.speedState.changingModel(from: model, to: opus).selection == .fast)
    }

    @Test func externalClaudeAdmissionRetainsItsHarnessAndCapabilities() throws {
        let model = ModelOption(id: "relay/model-a", displayName: "Model A", reasoningEfforts: [.low, .high],
            supportsFastMode: false, supportsDaybreakBlue: false, acceptsImages: false,
            provider: .claude, modelProvider: .init(id: "relay", name: "Relay"), isListed: true)
        let requested = TurnDispatcher.Settings(model: model, reasoning: .effort(.high),
            serviceTier: .clear, speedState: .selection(.standard), workingDirectory: "/tmp", selectionRevision: 1)
        let thread = try ThreadFixture.wire("claude_external", updatedAt: 1, fields: [
            "model": "relay/model-a", "modelProvider": "relay", "reasoningEffort": "high"
        ])
        #expect(requested.admitted(to: thread).model == model)
        var changed = thread
        changed.model = "relay/model-b"
        let admitted = requested.admitted(to: changed).model
        #expect(admitted.provider == .claude)
        #expect(admitted.modelProvider?.id == "relay")
        #expect(!admitted.isListed)
    }

    @Test func voiceThreadStartDoesNotOptIntoProviderFallback() async throws {
        let fixture = try await StopFixture.open()
        await fixture.socket.setStartedThread(try ThreadFixture.wire("voice", updatedAt: 1), model: nil, effort: nil)
        _ = try await fixture.gateway.startThread(model: "gpt-6.1-sol", cwd: "/tmp", serviceTier: nil,
            provider: .codex, serviceName: "RemoteCoder Voice", config: nil)
        let start = try await fixture.socket.request("thread/start")
        #expect(start.params?.objectValue?["acceptProviderFallback"] == nil)
        #expect(start.params?.objectValue?["provider"] == .string("codex"))
        await fixture.close()
    }

    @Test(arguments: ["claude_fallback", "copilot-fallback", "native-fresh", "native-fallback"],
          [ReasoningSelection.automatic, .effort(.ultra)])
    func newAdmissionDispatchesAndPersistsEffectiveSettings(threadID: String, reasoning: ReasoningSelection) async throws {
        let fixture = try await StopFixture.open()
        let fallback = threadID != "native-fresh"
        let model = threadID == "claude_fallback" ? "opus" : threadID == "copilot-fallback" ? "copilot/gpt-6.1-sol" : "gpt-6.1-sol"
        var admitted = try ThreadFixture.wire(threadID, updatedAt: 1, fields: [
            "model": model, "modelProvider": threadID == "claude_fallback" ? "claude" : threadID == "copilot-fallback" ? "copilot" : "openai",
            "reasoningEffort": "high", "extra": ["serviceTier": NSNull()]
        ])
        if !fallback { admitted.extra = nil }
        if threadID == "native-fallback" { admitted.model = nil; admitted.reasoningEffort = nil }
        await fixture.socket.setStartedThread(admitted, model: threadID == "native-fallback" ? model : nil,
            effort: threadID == "native-fallback" ? .high : nil)
        fixture.selectionCurrent = true
        let nativeModel = ModelOption(id: "gpt-6.1-sol", displayName: "Sol",
            reasoningEfforts: [.ultra], supportsFastMode: true, supportsDaybreakBlue: true,
            acceptsImages: true, provider: .codex, modelProvider: nil, isListed: true)
        let requestedModel = threadID == "native-fallback" ? try #require(ClaudeModelCatalog.model(for: "opus")) : nativeModel
        let settings = TurnDispatcher.Settings(model: requestedModel,
            reasoning: reasoning, serviceTier: .set(.fast), speedState: .selection(.fast),
            workingDirectory: "/tmp", selectionRevision: 0)
        let conversationID = UUID()
        let draft = try #require(await fixture.drafts.draft(for: .newChat(conversationID)))
        let session = await fixture.conversations.session(conversationID: conversationID, threadID: nil)
        try await session.restore()
        let message = ChatMessage(role: .user, text: "Hello")
        _ = try await session.submitDurably(message, input: "Hello")
        fixture.dispatcher.startTurn(.init(draft: draft, conversationID: conversationID,
            userMessageID: message.id, input: "Hello", interactionMode: .text, settings: settings), in: .start)
        await fixture.dispatcher.drain()
        let start = try await fixture.socket.request("thread/start")
        #expect(start.params?.objectValue?["acceptProviderFallback"] == .bool(true))
        #expect(start.params?.objectValue?["config"]?.objectValue?["model_reasoning_effort"]?.stringValue == reasoning.effort?.rawValue)
        let turn = try await fixture.socket.request("turn/start")
        #expect(turn.params?.objectValue?["threadId"]?.stringValue == threadID)
        #expect(turn.params?.objectValue?["model"]?.stringValue == model)
        let effectiveEffort: String? = fallback || reasoning != .automatic ? "high" : nil
        #expect(turn.params?.objectValue?["effort"]?.stringValue == effectiveEffort)
        #expect(turn.params?.objectValue?["serviceTier"]?.stringValue == (fallback ? nil : "fast"))
        #expect(turn.params?.objectValue?["cyberAccessProgram"]?.stringValue == (fallback ? nil : "daybreakBlue"))
        let saved = await fixture.metadata.metadata(for: threadID)
        #expect(saved?.modelID == model)
        #expect(saved?.reasoningSelectionID == (effectiveEffort == nil ? "automatic" : "effort-high"))
        #expect(saved?.fastModeEnabled == !fallback)
        #expect(fixture.admittedSettings?.model.id == model)
        await fixture.close()
    }

    @Test(arguments: [false, true])
    func successorWaitsForMatchingCompletionAndFullStopResponse(responseFirst: Bool) async throws {
        let fixture = try await StopFixture.open()
        let message = try await fixture.submit("Continue", steering: true)
        await fixture.session.accepted(message.id, turnID: fixture.turn.turnID)
        fixture.stop()
        let stop = try await fixture.socket.request("turn/interrupt")
        fixture.dispatcher.turnCompleted(threadID: fixture.turn.threadID, turnID: "unrelated")
        if responseFirst {
            try await fixture.socket.reply(stop, result: .object([:]))
            await fixture.waitForRefresh()
        }
        #expect(await fixture.socket.count("turn/start") == 0)
        await fixture.complete()
        #expect(fixture.turns.isBusy(conversationID: fixture.conversationID, threadID: fixture.turn.threadID))
        if !responseFirst { try await fixture.socket.reply(stop, result: .object([:])) }
        let next = try await fixture.socket.request("turn/start")
        #expect(next.params?.objectValue?["clientUserMessageId"]?.stringValue == message.id.uuidString)
        #expect(next.params?.objectValue?["input"]?.arrayValue?.first?.objectValue?["text"]?.stringValue == "Continue")
        await fixture.waitForSuccessor()
        fixture.dispatcher.turnCompleted(threadID: fixture.turn.threadID, turnID: fixture.turn.turnID)
        await fixture.close()
        #expect(await fixture.socket.count("turn/start") == 1)
    }

    @Test(arguments: [false, true])
    func failedStopNeverDispatchesTheAcceptedSteer(completionFirst: Bool) async throws {
        let fixture = try await StopFixture.open()
        let message = try await fixture.submit("Continue", steering: true)
        await fixture.session.accepted(message.id, turnID: fixture.turn.turnID)
        fixture.stop()
        let stop = try await fixture.socket.request("turn/interrupt")
        if completionFirst {
            await fixture.complete()
            #expect(fixture.turns.isBusy(conversationID: fixture.conversationID, threadID: fixture.turn.threadID))
        }
        try await fixture.socket.refuse(stop)
        await fixture.waitForFailure()
        if !completionFirst { await fixture.complete() }
        await fixture.close()
        #expect(await fixture.socket.count("turn/start") == 0)
        #expect(await fixture.socket.count("thread/queue/start") == 0)
        #expect((await fixture.session.snapshot()).messages.contains { $0.id == message.id })
    }

    @Test(arguments: ["native", "skipped", "notStarted", "conflict", "wait", "unknown", "wrongTurn"])
    func lateSteerKeepsBothDraftsAndNeverStartsAnotherReply(disposition: String) async throws {
        let fixture = try await StopFixture.open()
        if disposition != "native" {
            fixture.switched = try JSONDecoder().decode(ConversationSwitchHeader.self, from: Data(
                #"{"threadId":"thread","cwd":"/tmp","revision":4,"selection":{"provider":"claude","model":"sonnet","effort":"high","route":null,"serviceTier":null,"summary":null},"observationMode":"gateway","switched":true,"actions":["start","steer"]}"#.utf8))
        }
        func file(_ name: String) -> ComposerAttachment {
            .file(ComposerFileAttachment(id: UUID(), name: name, byteCount: 64,
                placement: .uploaded(UploadedFile(path: "/host/uploads/\(name)", bytes: 64, sha256: "ab"))))
        }
        let originals = [file("one.jpg"), file("two.jpg"), file("three.jpg")]
        let newer = file("new.pdf")
        let drafts = fixture.drafts
        drafts.setText("Original", in: fixture.draft)
        drafts.setAttachments(originals, in: fixture.draft)
        let outgoing = try #require(drafts.beginSending(fixture.draft))
        let message = try await fixture.submit("Original", steering: true)
        drafts.submitted(outgoing, conversationID: fixture.conversationID)
        fixture.steer(message, input: message.text, outgoing: outgoing)
        let method = disposition == "native" ? "turn/steer" : "conversation/input/submit"
        let request = try await fixture.socket.request(method)
        #expect(request.params?.objectValue?["expectedTurnId"]?.stringValue == "turn")
        drafts.setText("Newer", in: fixture.draft)
        drafts.setAttachments([newer], in: fixture.draft)
        await fixture.complete()
        if disposition == "native" {
            try await fixture.socket.turnEnded(request)
        } else {
            let reason = switch disposition {
            case "unknown": "inactiveUnknown"
            case "conflict": "turnChanged"
            case "wait": "busy"
            default: "turnNotRunning"
            }
            try await fixture.socket.reply(request, result: .object([
                "inputId": .string(message.id.uuidString), "threadId": .string("thread"),
                "turnId": .string(disposition == "wrongTurn" ? "other" : "turn"),
                "disposition": .string(disposition == "wrongTurn" ? "notStarted" : disposition), "reason": .string(reason)
            ]))
        }
        #expect(await waitUntil { !fixture.turns.isSteering(threadID: "thread") })
        let uncertain = disposition == "unknown" || disposition == "wrongTurn"
        #expect((await fixture.session.snapshot()).messages.contains { $0.id == message.id } == uncertain)
        let restored = ComposerDraftStore(directory: fixture.temporary.storage.root.appending(path: "drafts"))
        #expect(await drafts.flush())
        let draft = try #require(await restored.draft(for: .thread("thread")))
        #expect(restored.document(for: draft).content.expandedText == (uncertain ? "Newer" : "Original\nNewer"))
        #expect(draft.attachments == (uncertain ? [newer] : originals + [newer]))
        #expect(await fixture.socket.count(method) == 1)
        #expect(await fixture.socket.count("turn/start") == 0)
        await fixture.close()
    }

    @Test func lateSteerReceiptsMergeOnceAfterStopAndKeepOnlyAcceptedUntakenInput() async throws {
        let fixture = try await StopFixture.open()
        let original = try await fixture.submit("Original", steering: false)
        let taken = try await fixture.submit("Taken", steering: true)
        let first = try await fixture.submit("First", steering: true, input: "prompt First")
        for message in [original, taken, first] { await fixture.session.accepted(message.id, turnID: fixture.turn.turnID) }
        let takenID = taken.id.uuidString
        await fixture.session.ingest(try GatewayEventFixture.item("item/completed",
            item: .userMessage(id: takenID, content: [.text(text: "Taken", textElements: [])], clientId: takenID),
            threadID: fixture.turn.threadID, turnID: fixture.turn.turnID, ordinal: 1, startedAtMs: 1000, completedAtMs: 1000), replay: false)
        let uncertain = try await fixture.submit("Uncertain", steering: true)
        await fixture.session.submissionFailed(uncertain.id, failure: .uncertain("No receipt"))
        let second = try await fixture.submit("Second", steering: true, input: "prompt Second")
        let third = try await fixture.submit("Third", steering: true, input: "prompt Third")
        let rejected = try await fixture.submit("Rejected", steering: true)
        for message in [second, third, rejected] { fixture.steer(message, input: "prompt \(message.text)") }
        let requests = try await fixture.socket.requests("turn/steer", count: 3)
        fixture.stop()
        let stop = try await fixture.socket.request("turn/interrupt")
        await fixture.complete()
        try await fixture.socket.reply(stop, result: .object([:]))
        await fixture.waitForRefresh()
        #expect(fixture.turns.isBusy(conversationID: fixture.conversationID, threadID: fixture.turn.threadID))
        for request in requests.reversed() {
            if request.params?.objectValue?["clientUserMessageId"]?.stringValue == rejected.id.uuidString {
                try await fixture.socket.turnEnded(request)
            } else {
                try await fixture.socket.reply(request, result: .object(["turnId": .string(fixture.turn.turnID)]))
            }
        }
        let next = try await fixture.socket.request("turn/start")
        #expect(next.params?.objectValue?["input"]?.arrayValue?.first?.objectValue?["text"]?.stringValue == "prompt First\nprompt Second\nprompt Third")
        let mergedID = try #require(next.params?.objectValue?["clientUserMessageId"]?.stringValue.flatMap(UUID.init(uuidString:)))
        await fixture.waitForSuccessor()
        let snapshot = await fixture.session.snapshot()
        #expect(snapshot.messages.first { $0.id == mergedID }?.text == "First\nSecond\nThird")
        #expect(Set(snapshot.messages.map(\.id)).isDisjoint(with: [first.id, second.id, third.id]))
        #expect(Set(snapshot.messages.map(\.id)).isSuperset(of: [original.id, taken.id, uncertain.id, rejected.id]))
        await fixture.close()
        #expect(await fixture.socket.count("turn/start") == 1)
        #expect(await fixture.socket.count("thread/queue/start") == 0)
    }

    @Test(arguments: [false, true])
    func codexContinuesTheServerFIFOIncludingOtherDeviceEntries(hasLocalReceipt: Bool) async throws {
        let fixture = try await StopFixture.open()
        let remote = try JSONDecoder().decode(CodexAppServerV2.QueuedSubmission.self, from: Data("""
            {"id":"remote-first","clientUserMessageId":"other-device-client","input":[{"type":"futureInput"}]}
            """.utf8))
        var entries = [remote]
        if hasLocalReceipt {
            let local = ChatMessage(role: .user, text: "Local later")
            _ = try await fixture.session.submitToQueue(local, input: ConversationInput(local.text))
            let receipt = CodexAppServerV2.QueuedSubmission(id: "local-later", clientUserMessageId: local.id.uuidString)
            await fixture.session.queued(local.id, submission: receipt)
            entries.append(receipt)
        }
        await fixture.socket.setQueue(entries)
        fixture.stop()
        let stop = try await fixture.socket.request("turn/interrupt")
        await fixture.complete()
        try await fixture.socket.reply(stop, result: .object([:]))
        let next = try await fixture.socket.request("thread/queue/start")
        #expect(next.params?.objectValue?["queuedSubmissionId"]?.stringValue == "remote-first")
        #expect(next.params?.objectValue?["threadId"]?.stringValue == fixture.turn.threadID)
        await fixture.waitForSuccessor()
        await fixture.close()
        #expect(await fixture.socket.count("turn/start") == 0)
        #expect(await fixture.socket.count("thread/queue/start") == 1)
    }

    @Test func claudeContinuesTheGatewayQueueWhenTheGatewayAdvertisesIt() async throws {
        let fixture = try await StopFixture.open(threadID: "claude_queued")
        fixture.claudeQueue = true
        await fixture.socket.setQueue([CodexAppServerV2.QueuedSubmission(id: "claude-first", clientUserMessageId: "other-client")])
        fixture.stop()
        let stop = try await fixture.socket.request("turn/interrupt")
        await fixture.complete()
        try await fixture.socket.reply(stop, result: .object([:]))
        let next = try await fixture.socket.request("thread/queue/start")
        #expect(next.params?.objectValue?["queuedSubmissionId"]?.stringValue == "claude-first")
        #expect(next.params?.objectValue?["threadId"]?.stringValue == "claude_queued")
        let resume = try await fixture.socket.request("thread/resume")
        #expect(resume.params?.objectValue?["threadId"]?.stringValue == "claude_queued")
        await fixture.waitForSuccessor()
        await fixture.close()
    }

    @Test(arguments: [false, true])
    func geminiContinuesTheQueueAfterStopOnlyWhenAdvertised(advertised: Bool) async throws {
        let fixture = try await StopFixture.open(threadID: "antigravity_queued")
        fixture.antigravityFeatures = advertised ? [.queue] : []
        await fixture.socket.setQueue([.init(id: "gemini-first", clientUserMessageId: "other-client")])
        fixture.stop()
        let stop = try await fixture.socket.request("turn/interrupt")
        await fixture.complete()
        try await fixture.socket.reply(stop, result: .object([:]))
        await fixture.dispatcher.drain()
        #expect(await fixture.socket.count("thread/queue/start") == (advertised ? 1 : 0))
        await fixture.close()
    }

    @Test(arguments: [Bool?.none, false])
    func claudeQueueRowsAreUnconfirmedOnlyWhenTheHostIsKnownNotToQueue(claudeQueue: Bool?) async throws {
        let fixture = try await StopFixture.open(threadID: "claude_rolled_back")
        fixture.claudeQueue = claudeQueue
        let local = ChatMessage(role: .user, text: "Later")
        _ = try await fixture.session.submitToQueue(local, input: ConversationInput(local.text))
        await fixture.session.queued(local.id, submission: .init(id: local.id.uuidString, clientUserMessageId: local.id.uuidString))
        fixture.dispatcher.reconcileQueue(threadID: "claude_rolled_back")
        await fixture.dispatcher.drain()
        let row = await fixture.session.snapshot().messages.last
        #expect(row?.id == local.id)
        #expect(row?.delivery == (claudeQueue == nil ? .queued : .unconfirmed))
        #expect(await fixture.socket.count("thread/queue/list") == 0)
        await fixture.close()
    }

    @Test func retirementCancelsStopOwnershipAndLateSteerReceiptsCannotDispatch() async throws {
        let fixture = try await StopFixture.open()
        let steer = try await fixture.submit("Continue", steering: true)
        fixture.steer(steer, input: steer.text)
        _ = try await fixture.socket.request("turn/steer")
        fixture.stop()
        _ = try await fixture.socket.request("turn/interrupt")
        await fixture.complete()
        await fixture.close()
        #expect(!fixture.turns.isBusy(conversationID: fixture.conversationID, threadID: fixture.turn.threadID))
        #expect(!fixture.turns.isSteering(threadID: fixture.turn.threadID))
        #expect(await fixture.socket.count("turn/start") == 0)
        #expect(await fixture.socket.count("thread/queue/start") == 0)
    }

    @Test func quiescingReleasesStopOwnershipAndResumeCannotDispatchItsSuccessor() async throws {
        let fixture = try await StopFixture.open()
        let steer = try await fixture.submit("Continue", steering: true)
        await fixture.session.accepted(steer.id, turnID: fixture.turn.turnID)
        fixture.stop()
        let stop = try await fixture.socket.request("turn/interrupt")
        await fixture.complete()
        #expect(fixture.turns.isBusy(conversationID: fixture.conversationID, threadID: fixture.turn.threadID))
        fixture.dispatcher.quiesce()
        #expect(!fixture.turns.isBusy(conversationID: fixture.conversationID, threadID: fixture.turn.threadID))
        try await fixture.socket.reply(stop, result: .object([:]))
        await fixture.dispatcher.drain()
        fixture.dispatcher.resume()
        #expect((await fixture.session.snapshot()).messages.contains { $0.id == steer.id })
        await fixture.close()
        #expect(await fixture.socket.count("turn/start") == 0)
        #expect(await fixture.socket.count("thread/queue/start") == 0)
    }

    @Test func quiescingDuringMergedInputPersistenceKeepsAnUnsentReceiptAcrossColdRecovery() async throws {
        let fixture = try await StopFixture.open()
        let directory = fixture.temporary.storage.directory(for: .device)
            .appending(path: "conversations-v1/\(fixture.hostID)")
        do {
            try await withCheckpointWriteGate(directory.appending(path: "\(fixture.conversationID).sqlite")) { gate in
                let pasted = MessageAttachment(id: UUID(), content: .text("Log text\nSecond line"))
                let file = MessageAttachment(id: UUID(), content: .file(.init(path: "/tmp/report.txt", bytes: 17, sha256: "fixture-hash")))
                let first = ChatMessage(role: .user, text: "First", attachments: [pasted],
                    wasSteered: true, canonicalTurnID: fixture.turn.turnID)
                let second = ChatMessage(role: .user, text: "Second", attachments: [file],
                    wasSteered: true, canonicalTurnID: fixture.turn.turnID)
                _ = try await fixture.session.submitDurably(first, input: "Dispatch First\nLog text\nSecond line")
                _ = try await fixture.session.submitDurably(second, input: "Dispatch Second\n/tmp/report.txt")
                await fixture.session.accepted(first.id, turnID: fixture.turn.turnID)
                await fixture.session.accepted(second.id, turnID: fixture.turn.turnID)
                try await fixture.session.flush()
                fixture.stop()
                let stop = try await fixture.socket.request("turn/interrupt")
                try await fixture.socket.reply(stop, result: .object([:]))
                await fixture.waitForRefresh()
                gate.arm()
                await fixture.complete()
                try await gate.waitForWrite()

                let duringWrite = await fixture.session.snapshot()
                #expect(duringWrite.messages.count == 1)
                let merged = try #require(duringWrite.messages.first)
                #expect(![first.id, second.id].contains(merged.id))
                #expect(!merged.wasSteered)
                #expect(merged.text == "First\nSecond")
                #expect(merged.attachments == [pasted, file])
                #expect(fixture.turns.isBusy(conversationID: fixture.conversationID, threadID: fixture.turn.threadID))
                fixture.dispatcher.quiesce()
                #expect(!fixture.turns.isBusy(conversationID: fixture.conversationID, threadID: fixture.turn.threadID))
                gate.release()
                await fixture.dispatcher.drain()
                fixture.dispatcher.resume()
                await fixture.dispatcher.drain()

                let live = await fixture.session.snapshot()
                #expect(live.messages.count == 1)
                #expect(live.messages.first?.delivery == .notSent)
                #expect(live.messages.first?.text == "First\nSecond")
                #expect(live.messages.first?.attachments == [pasted, file])
                let cold = ConversationCheckpointStore(hostID: fixture.hostID, storage: fixture.temporary.storage,
                    primaryBudgetBytes: 512 * 1_024 * 1_024)
                let checkpoint = try #require(try await cold.load(fixture.conversationID, threadID: fixture.turn.threadID))
                #expect(checkpoint.submissions.count == 1)
                let saved = try #require(checkpoint.submissions[merged.id])
                #expect(saved.status == .failed)
                #expect(saved.input == "Dispatch First\nLog text\nSecond line\nDispatch Second\n/tmp/report.txt")
                #expect(saved.message.attachments == [pasted, file])
                let restored = await ConversationSession.make(conversationID: fixture.conversationID,
                    threadID: fixture.turn.threadID, checkpoints: cold)
                try await restored.restore()
                let reopened = await restored.snapshot()
                #expect(reopened.messages.map(\.id) == [merged.id])
                #expect(reopened.messages.first?.delivery == .notSent)
                #expect(reopened.messages.first?.text == "First\nSecond")
                #expect(reopened.messages.first?.attachments == [pasted, file])
                #expect(await fixture.socket.count("turn/start") == 0)
                #expect(await fixture.socket.count("thread/queue/start") == 0)
                #expect(!fixture.turns.isBusy(conversationID: fixture.conversationID, threadID: fixture.turn.threadID))
            }
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
    }
}

@MainActor
final class StopFixture: TurnDispatchHost {
    let temporary = TemporaryHostStorage()
    let hostID = UUID()
    let conversationID = UUID()
    let turn: RunningTurn
    let turns = TurnRegistry()
    let socket: StopSocket
    let gateway: GatewayClient
    let stops: TurnStops
    let conversations: ConversationSessions
    let drafts: ComposerDraftStore
    let settings = TurnDispatcher.Settings(model: .unlisted(id: "gpt-6.1-sol", modelProvider: nil, reportedEffort: .medium, reportedSpeed: nil),
        reasoning: .automatic, serviceTier: nil, speedState: .selection(.standard), workingDirectory: "/tmp", selectionRevision: 0)
    var switched: ConversationSwitchHeader?
    var selectionCurrent = false
    var claudeQueue: Bool? = false
    var antigravityFeatures: Set<AntigravityFeature> = []
    var admittedSettings: TurnDispatcher.Settings?
    var createdThreadReads: [String] = []
    var isRetired = false
    var refreshed = false
    var refreshWaiter: CheckedContinuation<Void, Never>?
    var failureWaiter: CheckedContinuation<Void, Never>?
    var failed = false
    let index: ConversationIndex
    let metadata: ConversationMetadataService
    lazy var dispatcher = TurnDispatcher(host: self, gateway: gateway, turns: turns, stops: stops,
        conversations: conversations, sessionIndex: index, metadata: metadata, drafts: drafts)
    var session: ConversationSession
    var draft: ComposerDraft

    private init(socket: StopSocket, gateway: GatewayClient, threadID: String) async throws {
        turn = RunningTurn(threadID: threadID, turnID: "turn")
        self.socket = socket
        self.gateway = gateway
        stops = TurnStops(gateway: gateway)
        index = ConversationIndex(hostID: hostID, storage: temporary.storage)
        conversations = ConversationSessions(hostID: hostID, sessionIndex: index, contentSubscriptions: RecordingContentSubscriptions(), storage: temporary.storage)
        metadata = ConversationMetadataService(remote: gateway, store: ConversationMetadataStore(hostID: hostID, storage: temporary.storage))
        drafts = ComposerDraftStore(directory: temporary.storage.root.appending(path: "drafts"))
        draft = try #require(await drafts.draft(for: .thread(threadID)))
        session = await conversations.session(conversationID: conversationID, threadID: threadID)
        try await session.restore()
        _ = turns.adopt(threadID: turn.threadID, turnID: turn.turnID)
    }

    static func open(threadID: String = "thread") async throws -> StopFixture {
        let socket = try StopSocket()
        let port = try await socket.start()
        let gateway = GatewayClient(config: .init(url: try #require(URL(string: "ws://127.0.0.1:\(port)")), authToken: "fixture", hostLabel: "Stop fixture"), routes: nil)
        try await gateway.connectIfNeeded()
        return try await StopFixture(socket: socket, gateway: gateway, threadID: threadID)
    }

    func submit(_ text: String, steering: Bool, input: String? = nil) async throws -> ChatMessage {
        let message = ChatMessage(role: .user, text: text, wasSteered: steering, canonicalTurnID: steering ? turn.turnID : nil)
        _ = try await session.submitDurably(message, input: input ?? text)
        return message
    }

    func steer(_ message: ChatMessage, input: String, outgoing: ComposerDraftStore.OutgoingMessage? = nil) {
        dispatcher.steer(.init(draft: draft, conversationID: conversationID, userMessageID: message.id, input: ConversationInput(input),
            interactionMode: .text, settings: settings), outgoing: outgoing, activeTurn: .init(threadID: turn.threadID, turnID: turn.turnID, jobID: "thread|turn"), context: SteerContext.note(shownText: nil))
    }

    func stop() {
        dispatcher.stop(turn, followUp: .init(conversationID: conversationID, draft: draft, settings: settings), feedback: feedbackForCurrentConversation())
    }

    func complete() async {
        _ = turns.complete(threadID: turn.threadID, turnID: turn.turnID)
        dispatcher.turnCompleted(threadID: turn.threadID, turnID: turn.turnID)
    }

    func waitForRefresh() async {
        if !refreshed { await withCheckedContinuation { refreshWaiter = $0 } }
    }

    func waitForFailure() async {
        if !failed { await withCheckedContinuation { failureWaiter = $0 } }
    }

    func waitForSuccessor() async {
        while turns.turn(forThread: turn.threadID)?.turnID != "successor" {
            await withCheckedContinuation { continuation in
                withObservationTracking { _ = turns.turn(forThread: turn.threadID) } onChange: { continuation.resume() }
            }
        }
    }

    func close() async {
        isRetired = true
        let tasks = dispatcher.cancelAll()
        await metadata.retire()
        await socket.stop()
        await gateway.disconnect()
        for task in tasks { await task.value }
        temporary.cleanUp()
    }

    func feedbackForCurrentConversation() -> (HapticEvent) -> Void {
        { [self] event in
            if event == .error { failed = true; failureWaiter?.resume(); failureWaiter = nil }
        }
    }
    func presentFailure(_ message: String, conversationID: UUID) {}
    func turnsChanged(_ change: TurnRegistryChange) {}
    func synchronizeConversationActivity() {}
    func retireGatewayJob(threadID: String, turnID: String?, jobID: String) {}
    func startActivityRefresh() { refreshed = true; refreshWaiter?.resume(); refreshWaiter = nil }
    func reconcileInputDelivery(threadID: String) async {}
    func readHistory(ofCreatedThread threadID: String) { createdThreadReads.append(threadID) }
    func threadStarted(_ thread: CodexAppServerV2.Thread, session: ConversationSession, settingsRevision: UInt64,
                       requestedServiceTier: CodexAppServerV2.ServiceTierOverride?, admittedSettings: TurnDispatcher.Settings?) async { self.admittedSettings = admittedSettings }
    func selectionIsCurrent(revision: UInt64, threadID: String) -> Bool { selectionCurrent }
    func queueSupport(threadID: String) async -> Bool? {
        switch AgentProvider.provider(forThreadID: threadID) {
        case .codex: true
        case .claude: claudeQueue
        case .antigravity: antigravityFeatures.contains(.queue)
        }
    }
}

actor StopSocket {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "StopSocket")
    private var startedThread: CodexAppServerV2.Thread?
    private var startModel: String?
    private var startEffort: CodexAppServerV2.ReasoningEffort?
    func setStartedThread(_ thread: CodexAppServerV2.Thread, model: String?, effort: CodexAppServerV2.ReasoningEffort?) {
        startedThread = thread
        startModel = model
        startEffort = effort
    }
    private var stopped = false
    private var connection: NWConnection?
    private var ready: CheckedContinuation<UInt16, Error>?
    private var received: [CodexAppServerV2.JSONRPC.Request] = []
    private var waiters: [(String, Int, AsyncStream<[CodexAppServerV2.JSONRPC.Request]>.Continuation)] = []
    private var queued: [CodexAppServerV2.QueuedSubmission] = []
    private var deletes = true
    private var forks = true

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            ready = continuation
            listener.stateUpdateHandler = { [weak self] state in Task { await self?.stateChanged(state) } }
            listener.newConnectionHandler = { [weak self] connection in Task { await self?.accept(connection) } }
            listener.start(queue: queue)
        }
    }

    private func stateChanged(_ state: NWListener.State) {
        if case .ready = state, let port = listener.port { ready?.resume(returning: port.rawValue); ready = nil }
        if case .failed(let error) = state { ready?.resume(throwing: error); ready = nil }
    }

    private func accept(_ connection: NWConnection) {
        self.connection = connection
        connection.start(queue: queue)
        receive(connection)
        Task { try? await send(.notification(.init(method: "daemon/ready", params: .object([
            "notificationEpoch": .string("fixture"), "notificationSequence": .number(0)])))) }
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, context, _, error in
            let opcode = (context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata)?.opcode
            if error != nil || opcode == .close { connection.cancel(); return }
            if opcode == .ping || opcode == .pong { Task { await self?.receive(connection) }; return }
            guard let data else { connection.cancel(); return }
            Task { await self?.handle(data, connection: connection) }
        }
    }

    private func handle(_ data: Data, connection: NWConnection) async {
        do {
            let frame = try JSONDecoder().decode(CodexAppServerV2.JSONRPC.Message.self, from: data)
            if case .request(let request) = frame {
                received.append(request)
                let satisfied = waiters.filter { count($0.0) >= $0.1 }
                waiters.removeAll { count($0.0) >= $0.1 }
                for waiter in satisfied {
                    waiter.2.yield(received.filter { $0.method == waiter.0 })
                    waiter.2.finish()
                }
                switch request.method {
                case "turn/interrupt", "turn/steer", "conversation/input/submit", "conversation/settings/update": break
                case "daemon/activeTurns":
                    try await reply(request, result: .object([
                        "epoch": .string("fixture"), "revision": .number(1), "activeTurns": .array([]),
                        "coverage": .object(["codex": .bool(true), "claude": .bool(true), "antigravity": .bool(true)]),
                        "externalActivity": .object(["sessions": .array([]), "claudeAvailable": .bool(true), "codexAvailable": .bool(true)]),
                        "agentOwners": .object([:]),
                    ]))
                case "thread/start":
                    var result: [String: JSONValue] = ["thread": try json(#require(startedThread))]
                    if let startModel { result["model"] = .string(startModel) }
                    if let startEffort { result["reasoningEffort"] = .string(startEffort.rawValue) }
                    try await reply(request, result: .object(result))
                case "thread/fork" where forks:
                    try await reply(request, result: .object(["thread": try json(#require(startedThread)),
                        "model": .string("gpt-6.1-sol"), "modelProvider": .string("openai"), "cwd": .string("/repo")]))
                case "thread/fork":
                    try await refuse(request)
                case "thread/resume":
                    try await reply(request, result: .object(["thread": try json(CodexAppServerV2.Thread.historyFixture())]))
                case "thread/queue/list":
                    try await reply(request, result: .object(["data": .array(queued.map { .object(["id": .string($0.id), "clientUserMessageId": .string($0.clientUserMessageId)]) })]))
                case "thread/queue/delete":
                    try await reply(request, result: .object(["deleted": .bool(deletes)]))
                case "turn/start", "thread/queue/start":
                    try await reply(request, result: .object(["turn": .object(["id": .string("successor"), "status": .string("inProgress"), "items": .array([])])]))
                default: try await reply(request, result: .object([:]))
                }
            }
            receive(connection)
        } catch {
            if !stopped { Issue.record(error) }
            connection.cancel()
        }
    }

    private func json<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    func count(_ method: String) -> Int { received.filter { $0.method == method }.count }
    func setQueue(_ entries: [CodexAppServerV2.QueuedSubmission]) { queued = entries }
    func setDeletes(_ deletes: Bool) { self.deletes = deletes }
    func setForks(_ forks: Bool) { self.forks = forks }
    func requests(_ method: String, count: Int) async throws -> [CodexAppServerV2.JSONRPC.Request] {
        if self.count(method) >= count { return received.filter { $0.method == method } }
        let pair = AsyncStream<[CodexAppServerV2.JSONRPC.Request]>.makeStream()
        waiters.append((method, count, pair.continuation))
        var iterator = pair.stream.makeAsyncIterator()
        guard let requests = await iterator.next() else { throw CancellationError() }
        return requests
    }
    func request(_ method: String) async throws -> CodexAppServerV2.JSONRPC.Request {
        try await requests(method, count: 1)[0]
    }
    func reply(_ request: CodexAppServerV2.JSONRPC.Request, result: JSONValue) async throws {
        try await send(.response(.init(id: request.id, result: result)))
    }
    func refuse(_ request: CodexAppServerV2.JSONRPC.Request) async throws {
        try await send(.error(.init(error: .init(code: -32603, data: nil, message: "Cleanup refused"), id: request.id)))
    }
    func turnEnded(_ request: CodexAppServerV2.JSONRPC.Request) async throws {
        try await send(.error(.init(error: .init(code: -32600, data: .object([
            "kind": .string("turnNotRunning"), "threadId": .string("thread"), "turnId": .string("turn"), "retryable": .bool(false),
        ]), message: "The turn ended"), id: request.id)))
    }
    private func send(_ frame: CodexAppServerV2.JSONRPC.Message) async throws {
        let connection = try #require(connection)
        let data = try JSONEncoder().encode(frame)
        let context = NWConnection.ContentContext(identifier: "jsonrpc", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
    func stop() {
        stopped = true
        connection?.cancel()
        listener.cancel()
        for waiter in waiters { waiter.2.finish() }
        waiters.removeAll()
    }
}

extension StopFixture {
    func switchedConversation(threadID: String) -> ConversationSwitchHeader? { switched }
    func switchSelectionConflicted(threadID: String) {}
}
