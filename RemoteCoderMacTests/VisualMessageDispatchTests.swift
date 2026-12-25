import Foundation
import Testing
@testable import RemoteCoder

@MainActor
@Suite(.serialized)
struct VisualMessageDispatchTests {
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func navigationDuringAdmissionKeepsTheDestinationAndContext(queue: Bool) async throws {
        let gateway = try FakeGatewayServer(threadID: "source", model: CodexModelFixtures.astraID, modelProvider: "openai")
        await gateway.serveVisuals()
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try await prepare(fixture)
        let source = try await present("source", title: "Source visual", digit: "a", on: screen)
        let sourceAddress = try #require(screen.openAddress)
        screen.pageChannel(for: .init(conversation: sourceAddress, title: source.title), version: source.version,
                           surface: UUID(), report: { _ in }).report(.error("Source failed"))
        screen.addVisualPin(to: .init(conversation: sourceAddress, title: source.title),
                            version: source.version, label: "Source pin", selector: "#source")
        if queue {
            let active = CodexGatewayDaemon.ActiveTurn(threadId: "source", turnId: "working",
                startedAtUnixSeconds: nil, startedAtSequence: nil, promptPreview: "Working", cwd: "/repo")
            screen.target.reconcileWithDaemonActiveTurns(.init(epoch: "visual-test", revision: 1, activeTurns: [active],
                coverage: .init(codex: true, claude: true),
                externalActivity: .init(sessions: [], claudeAvailable: true, codexAvailable: true), agentOwners: [:]), observedAt: .now)
        }
        screen.input = "Use this visual"
        #expect(screen.canQueueCurrentMessage == queue)
        await gateway.holdRequest("initialize")
        await screen.target.gatewayClient.disconnect()
        await screen.target.gatewayConnectivityChanged(.disconnected)
        let draft = try #require(screen.currentDraft)
        let document = try #require(screen.composerDocument)
        let resolved = ChatScreenModel.ResolvedDispatchMessage(content: .composed(document.content), fileAttachments: [])
        let sending = Task {
            if queue { return await screen.queue() }
            try await screen.dispatch(resolved, draft: draft, interactionMode: .text)
            return true
        }
        defer { sending.cancel() }
        try #require(await waitUntil { await gateway.hasHeldRequest })
        try #require(await waitUntil { screen.sendProgressNotice != nil })
        _ = try await present("other", title: "Other visual", digit: "b", on: screen)
        await gateway.releaseRequest()
        #expect(try await sending.value)
        let method = queue ? "thread/queue/add" : "turn/start"
        let (thread, prompt) = try await delivered(method, through: gateway)
        #expect(thread == "source")
        let blocks = try #require(InlinePastedText.parse(prompt)?.visualContexts)
        #expect(blocks == [VisualContext(title: source.title, version: source.version.reference.digest,
            open: true, sent: false, pins: [.init(n: 1, label: "Source pin", selector: "#source")], errors: ["Source failed"])])
        #expect(screen.openAddress?.threadID == "other")
    }

    @Test(.timeLimit(.minutes(1)), arguments: zip([false, true], [false, true]))
    func coldSavePrecedesComposedAndPageSubmissions(pageSend: Bool, refused: Bool) async throws {
        let gateway = try FakeGatewayServer(threadID: "source", model: CodexModelFixtures.astraID, modelProvider: "openai")
        await gateway.serveVisuals()
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try await prepare(fixture)
        let row = try await present("source", title: "Checklist", digit: "c", on: screen)
        let channel = screen.pageChannel(for: .init(conversation: try #require(screen.openAddress), title: row.title),
            version: row.version, surface: UUID(), report: { _ in })
        if refused { await gateway.refuseVisualWrites() }
        await gateway.holdRequest("visual/state/read")
        let loading = Task { try await channel.load() }
        try #require(await waitUntil { await gateway.hasHeldRequest })
        let saving = channel.save(#"{"packed":true}"#)
        screen.input = "Continue"
        let started = AsyncStream<Void>.makeStream()
        let sending = Task {
            started.continuation.yield(())
            started.continuation.finish()
            if pageSend { try await channel.send("Continue") }
            else { #expect(await screen.send()) }
        }
        for await _ in started.stream { break }
        await gateway.releaseRequest()
        _ = try await loading.value
        try await sending.value
        let (thread, prompt) = try await delivered("turn/start", through: gateway)
        #expect(thread == "source")
        let blocks = try #require(InlinePastedText.parse(prompt)?.visualContexts)
        #expect(blocks == [VisualContext(title: row.title, version: row.version.reference.digest,
            open: true, sent: pageSend, pins: [], errors: [], state: refused ? nil : .init(revision: 1, path: "/state/source/Checklist"))])
        #expect(await gateway.requests("visual/state/write").first?.objectValue?["json"] == .string(#"{"packed":true}"#))
        if refused {
            await #expect(throws: VisualStateError.self) { try await saving.value }
        } else {
            try await saving.value
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func pageSendKeepsOtherTouchesAndQuestionRepliesKeepDraftPins() async throws {
        let gateway = try FakeGatewayServer(threadID: "source", model: CodexModelFixtures.astraID, modelProvider: "openai")
        await gateway.serveVisuals()
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try await prepare(fixture)
        let row = try await present("source", title: "Checklist", digit: "c", on: screen)
        let address = try #require(screen.openAddress)
        let checklist = VisualID(conversation: address, title: row.title)
        let first = screen.pageChannel(for: checklist, version: row.version, surface: UUID(), report: { _ in })
        let other = screen.pageChannel(for: .init(conversation: address, title: "Budget"),
            version: row.version, surface: UUID(), report: { _ in })
        screen.addVisualPin(to: checklist, version: row.version, label: "Detail", selector: "#detail")
        let saving = first.save("true")
        try await other.send("Budget ready")
        let (_, pagePrompt) = try await delivered("turn/start", through: gateway)
        #expect(InlinePastedText.parse(pagePrompt)?.visualContexts.map(\.title) == ["Budget"])
        try await saving.value

        screen.closeVisual()
        let draft = try #require(screen.currentDraft)
        let session = await screen.target.conversations.session(threadID: "source")
        let record = QuestionRecord(itemId: "question", turnId: "turn-1", ordinal: 2, askedAtMs: nil,
            revision: 1, questions: [.init(index: 0, title: "Which approach?", options: ["Patch"],
                                         resolution: .pending, answer: nil)])
        let questioned = try await session.mergeQuestions(.init(threadId: "source", epoch: "fixture", revision: 1,
            coverage: .ready, reason: nil, records: [record], pendingItemIds: [record.itemId], missingItemIds: []))
        await screen.publish(questioned)
        let reply = QuestionReplyEnvelope.Entry(itemID: record.itemId, index: 0,
            reply: .init(question: "Which approach?", answer: "Patch"))
        let questionAddress = QuestionAddress(conversation: address, itemID: record.itemId)
        let messageID = try await screen.answerQuestion(questionAddress, entries: [reply], version: .init(epoch: "fixture", revision: 1))
        let question = try #require(await session.snapshot().messages.first { $0.id == messageID })
        #expect(question.visualContexts.map(\.title) == ["Checklist"])
        #expect(question.visualContexts.first?.state?.revision == 1)
        #expect(question.visualContexts.first?.pins == [])
        #expect(draft.attachments.compactMap(\.visualPin).map(\.label) == ["Detail"])
    }

    @Test func acceptedContextDoesNotClearErrorsReportedAfterItWasBuilt() throws {
        let touches = VisualTouches()
        let visual = VisualID(conversation: .init(hostID: UUID(), threadID: "editing"), title: "Plan")
        let url = try #require(URL(string: "rc-visual:" + String(repeating: "a", count: 64)))
        let version = VisualVersion(reference: try #require(HTMLVisualReference(url: url)), itemID: "plan")
        func contexts() -> VisualTouches.Batch {
            touches.contexts(for: touches.capture(for: visual.conversation), open: (visual, version), sent: nil, fixing: nil,
                             pins: [], catalog: .empty, known: [:])
        }
        touches.recordError("Before submit", on: visual, version: version)
        let first = contexts()
        #expect(first.contexts.first?.errors == ["Before submit"])
        touches.recordError("During persistence", on: visual, version: version)
        touches.accepted(first)
        let next = contexts()
        #expect(next.contexts.first?.errors == ["Before submit", "During persistence"])
        touches.accepted(next)
        #expect(contexts().contexts.first?.errors == [])
    }

    @Test(.timeLimit(.minutes(1)))
    func returningToACachedVisualCanOpenItBeforeTheNextSnapshot() async throws {
        let gateway = try FakeGatewayServer()
        await gateway.serveVisuals()
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try await prepare(fixture)
        let row = try await present("source", title: "Gallery", digit: "a", on: screen)
        screen.showTranscript(identity: "other", threadID: "other")
        #expect(screen.viewer.presented == nil)
        screen.showTranscript(identity: "source", threadID: "source")
        screen.openVisual(row, from: row.rowID)
        #expect(screen.viewer.presented?.source == row.rowID)
    }

    @Test(.timeLimit(.minutes(1)))
    func delayedCommandResolvesTheCurrentThreadDirectory() async throws {
        let gateway = try FakeGatewayServer()
        await gateway.serveVisuals()
        let fixture = await WorkspaceFixture(miniGatewayPort: try await gateway.start())
        defer { await fixture.cleanUp(); await gateway.stop() }
        let screen = try await prepare(fixture)
        let row = try await present("source", title: "Repository", digit: "d", on: screen)
        screen.workingDirectory = nil
        let visual = VisualID(conversation: try #require(screen.openAddress), title: row.title)
        let channel = screen.pageChannel(for: visual, version: row.version, surface: UUID(), report: { _ in })
        func request(_ id: VisualID, _ cwd: String?) throws -> LiveCommandRequest {
            try screen.visualCommandRequest(.init(argv: ["git", "status"], cwd: cwd, timeout: .seconds(2), finishOnDisconnect: true),
                                            for: id, version: row.version)
        }
        screen.updateWorkingDirectory("/repo/source")
        let current = try request(visual, nil)
        #expect(current.cwd == "/repo/source" && current.finishOnDisconnect)
        #expect(current.visual?.threadId == "source")
        #expect(current.visual?.title == "Repository")
        #expect(current.visual?.digest == row.version.reference.digest)
        #expect(try request(visual, "src").cwd == "/repo/source/src")
        screen.setActiveSessionID("other")
        for cwd in [nil, "/explicit"] {
            #expect(throws: VisualStateError.self) {
                try channel.commands.start(1, .init(argv: ["git", "status"], cwd: cwd, timeout: nil, finishOnDisconnect: false))
            }
        }
        await #expect(throws: VisualStateError.self) { _ = try await channel.load() }
        await #expect(throws: VisualStateError.self) { try await channel.save("{}").value }
        let missing = try ThreadFixture.basic("other", updatedAt: 100, fields: ["cwd": ""])
        screen.resumeConversation(missing)
        let other = VisualID(conversation: try #require(screen.openAddress), title: row.title)
        #expect(throws: VisualStateError.self) { try request(other, "src") }
        #expect(try request(other, "/explicit").cwd == "/explicit")
    }

    private func prepare(_ fixture: WorkspaceFixture) async throws -> ChatScreenModel {
        await fixture.restoreCachedModels()
        let screen = try #require(fixture.workspace.selectedScreen)
        await screen.target.prepareIfNeeded()
        try await screen.target.connectNow(within: .seconds(5))
        try #require(await waitUntil { screen.target.isGatewayConnected && screen.target.supportsVisualState })
        return screen
    }

    private func present(_ threadID: String, title: String, digit: Character,
                         on screen: ChatScreenModel) async throws -> VisualRow {
        let session = await screen.target.conversations.session(threadID: threadID)
        let digest = String(repeating: digit, count: 64)
        let item: JSONValue = .object(["type": .string("mcpToolCall"), "id": .string("publication-" + threadID),
            "server": .string("remotecoder"), "tool": .string("publish_visual"), "status": .string("completed"),
            "arguments": .object([:]), "rcVisual": .object(["digest": .string(digest), "title": .string(title)])])
        let turnID = "publication-turn"
        await session.ingest(try GatewayEventFixture.turn("item/completed", params: [
            "threadId": .string(threadID), "turnId": .string(turnID), "item": item]), replay: false)
        await session.ingest(try GatewayEventFixture.turn("turn/completed", params: [
            "threadId": .string(threadID), "turn": .object(["id": .string(turnID), "status": .string("completed")])]), replay: false)
        screen.showTranscript(identity: threadID, threadID: threadID)
        screen.setActiveSessionID(threadID)
        screen.selectDraft(.thread(threadID))
        try #require(await screen.prepareDraft())
        await screen.adopt(session)
        let row = try #require(screen.streamItems.compactMap { item in
            if case .visual(let row) = item { return row }
            return nil
        }.first)
        screen.openVisual(row, from: nil)
        return row
    }

    private func delivered(_ method: String, through gateway: FakeGatewayServer) async throws -> (String, String) {
        try #require(await waitUntil { await !gateway.requests(method).isEmpty })
        let request = try #require(await gateway.requests(method).first?.objectValue)
        let thread = try #require(request["threadId"]?.stringValue)
        let prompt = try #require(request["input"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        return (thread, prompt)
    }
}
