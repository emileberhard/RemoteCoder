import Foundation
import Testing
@testable import RemoteCoderCore

@MainActor
@Suite(.serialized)
struct EditAsForkDispatchTests {
    private let point = NewChatSetup.ForkPoint(threadID: "thread", lastTurnID: "turn-1")

    @Test func aForkPointForksTheSourceInsteadOfStartingAThreadAndLeavesTheSourceSessionAlone() async throws {
        let fixture = try await StopFixture.open()
        await fixture.socket.setStartedThread(try ThreadFixture.wire("forked", updatedAt: 1), model: nil, effort: nil)
        let source = await fixture.session.snapshot()
        let edit = try await editDraft("Edited", in: fixture)

        fixture.dispatcher.startTurn(edit.submission, in: .fork(point))
        await fixture.dispatcher.drain()

        let fork = try await fixture.socket.request("thread/fork")
        #expect(fork.params?.objectValue?["threadId"]?.stringValue == "thread")
        #expect(fork.params?.objectValue?["lastTurnId"]?.stringValue == "turn-1")
        #expect(await fixture.socket.count("thread/start") == 0)
        let turn = try await fixture.socket.request("turn/start")
        #expect(turn.params?.objectValue?["threadId"]?.stringValue == "forked")
        #expect(turn.params?.objectValue?["input"]?.arrayValue?.first?.objectValue?["text"]?.stringValue == "Edited")
        #expect(edit.draft.destination == ComposerDraftStore.Destination.thread("forked").key)
        #expect(fixture.createdThreadReads == ["forked"])
        let after = await fixture.session.snapshot()
        #expect(after.threadID == source.threadID)
        #expect(after.messages == source.messages)
        await fixture.close()
    }

    @Test(arguments: ["gpt-6.1-sol", "claude-opus-5-6"])
    func aForkOfASwitchedChatSendsThroughTheChatWithTheComposersModel(forkedModel: String) async throws {
        let fixture = try await StopFixture.open()
        fixture.switched = try JSONDecoder().decode(ConversationSwitchHeader.self,
            from: JSONSerialization.data(withJSONObject: forkHeader(9, forkedModel).merging(["threadId": "claude_source"]) { $1 }))
        await fixture.socket.setStartedThread(try ThreadFixture.wire("claude_forked", updatedAt: 1,
            fields: ["rcConversation": forkHeader(4, forkedModel)]), model: nil, effort: nil)
        let edit = try await editDraft("Edited", in: fixture)

        fixture.dispatcher.startTurn(edit.submission, in: .fork(.init(threadID: "claude_source", lastTurnID: "turn-1")))
        var revision = 4
        if forkedModel != fixture.settings.model.id {
            let save = try await fixture.socket.request("conversation/settings/update")
            let selection = save.params?.objectValue?["selection"]?.objectValue
            #expect(selection?["provider"]?.stringValue == "codex")
            #expect(selection?["model"]?.stringValue == fixture.settings.model.id)
            revision = 5
            let saved = try JSONDecoder().decode(JSONValue.self,
                from: JSONSerialization.data(withJSONObject: forkHeader(revision, fixture.settings.model.id)))
            try await fixture.socket.reply(save, result: .object(["status": .string("saved"), "conversation": saved]))
        }
        let submit = try await fixture.socket.request("conversation/input/submit")
        #expect(submit.params?.objectValue?["threadId"]?.stringValue == "claude_forked")
        #expect(submit.params?.objectValue?["expectedRevision"] == .number(Double(revision)))
        try await fixture.socket.reply(submit, result: .object([
            "inputId": .string(edit.submission.userMessageID.uuidString), "threadId": .string("claude_forked"),
            "turnId": .string("successor"), "disposition": .string("accepted")]))
        await fixture.dispatcher.drain()

        #expect(await fixture.socket.count("conversation/settings/update") == (revision == 4 ? 0 : 1))
        #expect(await fixture.socket.count("turn/start") == 0)
        #expect(edit.draft.destination == ComposerDraftStore.Destination.thread("claude_forked").key)
        #expect(fixture.createdThreadReads == ["claude_forked"])
        let row = await edit.session.snapshot().messages.first { $0.id == edit.submission.userMessageID }
        #expect(row?.delivery != .notSent)
        await fixture.close()
    }

    @Test func aForkThatRefusesTheComposersModelKeepsTheMessageUnsentInTheFork() async throws {
        let fixture = try await StopFixture.open()
        await fixture.socket.setStartedThread(try ThreadFixture.wire("claude_forked", updatedAt: 1,
            fields: ["rcConversation": forkHeader(4, "claude-opus-5-6")]), model: nil, effort: nil)
        let edit = try await editDraft("Edited", in: fixture)

        fixture.dispatcher.startTurn(edit.submission, in: .fork(point))
        try await fixture.socket.refuse(fixture.socket.request("conversation/settings/update"))
        await fixture.dispatcher.drain()

        #expect(await fixture.socket.count("conversation/input/submit") == 0)
        #expect(fixture.admittedSettings == nil)
        #expect(fixture.createdThreadReads == ["claude_forked"])
        #expect(edit.draft.destination == ComposerDraftStore.Destination.thread("claude_forked").key)
        let row = await edit.session.snapshot().messages.first { $0.id == edit.submission.userMessageID }
        #expect(row?.delivery == .notSent)
        await fixture.close()
    }

    @Test func aRefusedForkLeavesTheMessageNotSentAndTheNextSendForksAgain() async throws {
        let fixture = try await StopFixture.open()
        await fixture.socket.setStartedThread(try ThreadFixture.wire("forked", updatedAt: 1), model: nil, effort: nil)
        await fixture.socket.setForks(false)
        let edit = try await editDraft("Edited", in: fixture)

        fixture.dispatcher.startTurn(edit.submission, in: .fork(point))
        await fixture.dispatcher.drain()

        let row = await edit.session.snapshot().messages.first { $0.id == edit.submission.userMessageID }
        #expect(row?.delivery == .notSent)
        #expect(await fixture.socket.count("thread/start") == 0)
        #expect(await fixture.socket.count("turn/start") == 0)
        #expect(fixture.createdThreadReads.isEmpty)
        let kept = try #require(edit.draft.newChat?.forkPoint)
        #expect(kept == point)

        await fixture.socket.setForks(true)
        let retry = ChatMessage(role: .user, text: "Edited again")
        _ = try await edit.session.submitDurably(retry, input: "Edited again")
        fixture.dispatcher.startTurn(.init(draft: edit.draft, conversationID: edit.conversationID, userMessageID: retry.id,
                                           input: "Edited again", interactionMode: .text, settings: fixture.settings),
                                     in: .fork(kept))
        await fixture.dispatcher.drain()

        #expect(try await fixture.socket.requests("thread/fork", count: 2).count == 2)
        let turn = try await fixture.socket.request("turn/start")
        #expect(turn.params?.objectValue?["threadId"]?.stringValue == "forked")
        #expect(await fixture.socket.count("thread/start") == 0)
        await fixture.close()
    }

    @Test func aNewThreadReadsItsHistoryOnlyOnceItsFirstTurnCompletes() async throws {
        let fixture = try await StopFixture.open()
        await fixture.socket.setStartedThread(try ThreadFixture.wire("fresh", updatedAt: 1), model: nil, effort: nil)
        let conversationID = UUID()
        let draft = try #require(await fixture.drafts.draft(for: .newChat(UUID())))
        let session = await fixture.conversations.session(conversationID: conversationID, threadID: nil)
        try await session.restore()
        let message = ChatMessage(role: .user, text: "Hello")
        _ = try await session.submitDurably(message, input: "Hello")

        fixture.dispatcher.startTurn(.init(draft: draft, conversationID: conversationID, userMessageID: message.id, input: "Hello",
                                           interactionMode: .text, settings: fixture.settings), in: .start)
        await fixture.dispatcher.drain()
        #expect(fixture.createdThreadReads.isEmpty)

        fixture.dispatcher.turnCompleted(threadID: "fresh", turnID: "successor")
        fixture.dispatcher.turnCompleted(threadID: "fresh", turnID: "successor")
        #expect(fixture.createdThreadReads == ["fresh"])
        await fixture.close()
    }

    private func forkHeader(_ revision: Int, _ model: String) -> [String: Any] {
        ["threadId": "claude_forked", "cwd": "/repo", "revision": revision, "observationMode": "gateway", "switched": true,
         "actions": ["start", "fork"],
         "selection": ["provider": model.hasPrefix("claude") ? "claude" : "codex", "model": model]]
    }

    private struct EditDraft {
        let conversationID: UUID
        let draft: ComposerDraft
        let session: ConversationSession
        let submission: TurnDispatcher.Submission
    }

    private func editDraft(_ text: String, in fixture: StopFixture) async throws -> EditDraft {
        let conversationID = UUID()
        let draft = try #require(await fixture.drafts.draft(for: .newChat(UUID())))
        fixture.drafts.setNewChatSetup(NewChatSetup(workingDirectory: "/repo", modelID: "gpt-6.1-sol", reasoning: .automatic,
                                                    speed: nil, forkPoint: point), in: draft)
        fixture.drafts.setText(text, in: draft)
        let outgoing = try #require(fixture.drafts.beginSending(draft))
        let session = await fixture.conversations.session(conversationID: conversationID, threadID: nil)
        try await session.restore()
        let message = ChatMessage(role: .user, text: text)
        _ = try await session.submitDurably(message, input: text)
        fixture.drafts.submitted(outgoing, conversationID: conversationID)
        return EditDraft(conversationID: conversationID, draft: draft, session: session,
                         submission: .init(draft: draft, conversationID: conversationID, userMessageID: message.id, input: ConversationInput(text),
                                           interactionMode: .text, settings: fixture.settings))
    }
}
