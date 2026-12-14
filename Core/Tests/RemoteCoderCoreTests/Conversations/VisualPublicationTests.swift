import Foundation
import Testing
@testable import RemoteCoderCore

struct VisualPublicationTests: ConversationHistoryFixtures {
    private let digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    private var embed: String { "![Chart](rc-visual:\(digest))" }

    private func publication(_ type: String, id: String = "publication", title: String = "Chart", referenceDigest: String? = nil, marker: String? = nil) throws -> CodexAppServerV2.ThreadItem {
        let json = """
        {"type":"\(type)","id":"\(id)","server":"remotecoder","namespace":"remotecoder",
         "tool":"publish_visual","status":"completed","arguments":{},"success":true,
         "rcVisual":{"digest":"\(referenceDigest ?? digest)","title":"\(title)","marker":\(marker.map { "\"\($0)\"" } ?? "null")}}
        """
        return try JSONDecoder().decode(CodexAppServerV2.ThreadItem.self, from: Data(json.utf8))
    }

    @Test(arguments: ["mcpToolCall", "dynamicToolCall"])
    func successfulPublicationIsVisibleWithoutAnAuthoredReplyAndSurvivesHistoryAndCheckpoint(type: String) throws {
        let item = try publication(type)
        var live = ConversationState(conversationID: UUID(), threadID: "thread")
        live.apply(try event("item/completed", item: item, ordinal: 1))
        live.apply(try GatewayEventFixture.turn(.object(["threadId": .string("thread"), "turn": .object([
            "id": .string("turn"), "status": .string("completed")])]), method: "turn/completed"))
        let snapshot = ConversationProjection.project(live)
        #expect(snapshot.items.map(\.id).contains("published-visual-publication"))
        #expect(snapshot.messages.isEmpty)
        #expect(!snapshot.items.contains { if case .turnOutcome = $0 { true } else { false } })
        #expect(snapshot.forkBoundaries.isEmpty)
        #expect(snapshot.items.compactMap(\.actionTarget).isEmpty)
        var historical = ConversationState(conversationID: live.conversationID, threadID: "thread")
        historical.merge(history(items: [item], status: .completed))
        #expect(ConversationProjection.project(historical).items.map(\.id) == snapshot.items.map(\.id))
        let stored = try JSONEncoder().encode(live.checkpoint)
        var restored = ConversationState(conversationID: live.conversationID, threadID: "thread")
        restored.restore(try JSONDecoder().decode(ConversationState.Checkpoint.self, from: stored))
        #expect(ConversationProjection.project(restored).items.map(\.id) == snapshot.items.map(\.id))
    }

    @Test func duplicatePublicationsProduceOneCatalogEntryForTheirTitle() throws {
        let url = try #require(URL(string: "rc-visual:" + digest))
        let version = VisualVersion(reference: try #require(HTMLVisualReference(url: url)), itemID: "latest")
        let publication = PublishedVisual(title: "Chart", version: version)
        let catalog = VisualCatalog.assemble(publications: [publication, publication], coversNewestHistory: true,
                                             coversOldestHistory: true)
        #expect(catalog.visuals.map(\.title) == ["Chart"])
        #expect(catalog.visual(titled: "Chart")?.latest == version)
    }

    @Test(arguments: ["mcpToolCall", "dynamicToolCall"])
    func markerPlacesOnlyThePublishedVersionInTheAssistantReply(type: String) throws {
        let item = try publication(type, marker: embed)
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        state.apply(try event("item/completed", item: item, ordinal: 1))
        let draft = ConversationProjection.project(state)
        #expect(draft.visuals.visual(titled: "Chart") != nil)
        #expect(!draft.items.contains { if case .visual = $0 { true } else { false } })
        let before = "Before\n```markdown\n\(embed)\n```"
        let reply = CodexAppServerV2.ThreadItem.agentMessage(id: "answer", text: "\(before)\n\(embed)\nAfter")
        state.apply(try event("item/completed", item: reply, ordinal: 2))
        let placed = ConversationProjection.project(state)
        #expect(placed.messages.map(\.text) == [before, "After"])
        #expect(placed.items.suffix(3).map(\.id) == [
            "message-\(try #require(placed.messages.first).id)", "published-visual-publication",
            "message-\(try #require(placed.messages.last).id)"])
        var restored = ConversationState(conversationID: state.conversationID, threadID: "thread")
        restored.restore(try JSONDecoder().decode(ConversationState.Checkpoint.self, from: JSONEncoder().encode(state.checkpoint)))
        #expect(ConversationProjection.project(restored).items.map(\.id) == placed.items.map(\.id))
        var historyState = ConversationState(conversationID: UUID(), threadID: "thread")
        historyState.merge(history(items: [item, .agentMessage(id: "answer", text: embed)]))
        let only = ConversationProjection.project(historyState)
        #expect(only.messages.isEmpty)
        #expect(only.items.filter { $0.id == "published-visual-publication" }.count == 1)
    }

    @Test func onlySettledBubblesCanOfferMessageActions() {
        var message = ChatMessage(role: .user, text: "Send me the chart")
        for delivery in [ChatMessage.Delivery.queueing, .queued, .notSent, .unconfirmed, .sending, .pendingSteer] {
            message.delivery = delivery
            #expect(ChatStreamItem.message(message).actionTarget == nil)
        }
        message.delivery = .steered
        #expect(ChatStreamItem.message(message).actionTarget?.message.id == message.id)
    }

    @Test func mixedReplyOffersOneActionTargetOnItsLastPart() throws {
        for (text, prose) in [(embed, ""), ("Before\n" + embed, "Before"),
                              (embed + "\nAfter", "After"), ("Before\n" + embed + "\nAfter", "Before\n\nAfter")] {
            let item = try publication("mcpToolCall", marker: embed)
            var state = ConversationState(conversationID: UUID(), threadID: "thread")
            state.merge(history(items: [item, .agentMessage(id: "answer", text: text)], status: .completed))
            let snapshot = ConversationProjection.project(state)
            let target = try #require(snapshot.items.last?.actionTarget)
            #expect(snapshot.items.compactMap(\.actionTarget).count == 1)
            #expect(target.fragmentIDs == snapshot.messages.map(\.id))
            #expect(target.message.text == prose)
            #expect(snapshot.forkBoundaries[target.message.id] == .turnEnd("turn"))
        }
    }

    @Test func visualActionsFollowTheAnswerAcrossStreamingAndLaterVersions() throws {
        let first = try publication("mcpToolCall", marker: embed)
        let answer = CodexAppServerV2.ThreadItem.agentMessage(id: "answer", text: "Before\n" + embed)
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        state.apply(try event("item/completed", item: first, ordinal: 1))
        state.apply(try event("item/started", item: answer, ordinal: 2))
        #expect(ConversationProjection.project(state).items.compactMap(\.actionTarget).isEmpty)
        state.apply(try event("item/completed", item: answer, ordinal: 2))
        let settled = ConversationProjection.project(state)
        let target = try #require(settled.items.last?.actionTarget)
        #expect(settled.forkBoundaries[target.message.id] == .item(turnID: "turn", itemID: "answer"))

        let latest = try publication("mcpToolCall", id: "latest", referenceDigest: String(repeating: "e", count: 64))
        var history = ConversationState(conversationID: UUID(), threadID: "thread")
        history.merge(.fixture(wire: entries([latest], turnID: "later") + entries([first, answer], turnID: "turn"),
                               turns: [summary("later", status: .completed), summary("turn", status: .completed)]))
        let loaded = ConversationProjection.project(history)
        let earlier = try #require(loaded.items.first { $0.id == "published-visual-publication" })
        #expect(earlier.actionTarget?.message.id == target.message.id)
        #expect(loaded.forkBoundaries[target.message.id] == .turnEnd("turn"))
        #expect(loaded.items.last?.actionTarget == nil)
    }

    @Test func twoVisualsInOneReplyHaveOneForkBoundary() throws {
        let marker = "![Table](rc-visual:\(digest))"
        let first = try publication("mcpToolCall", marker: embed)
        let second = try publication("mcpToolCall", id: "table", title: "Table", marker: marker)
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        state.merge(history(items: [first, second, .agentMessage(id: "answer", text: embed + "\n" + marker)], status: .completed))
        let snapshot = ConversationProjection.project(state)
        #expect(snapshot.items.compactMap(\.actionTarget).count == 1)
        let last = try #require(snapshot.items.last?.actionTarget)
        #expect(snapshot.forkBoundaries[last.message.id] == .turnEnd("turn"))
    }

    @Test func oldEmbedHasNoPlacementAuthority() throws {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        state.merge(history(items: [try publication("mcpToolCall"), .agentMessage(id: "answer", text: embed)]))
        let items = ConversationProjection.project(state).items
        #expect(items.contains { $0.id == "published-visual-publication" })
    }

    @Test func publicationMetadataValidatesTheReferenceAtDecodeAndSurvivesReencoding() throws {
        for type in ["mcpToolCall", "dynamicToolCall"] {
            let item = try publication(type)
            #expect(item.publishedVisual?.reference.digest == digest)
            #expect(item.publishedVisual?.title == "Chart")
            let encoded = try JSONEncoder().encode(item)
            #expect(try JSONDecoder().decode(CodexAppServerV2.ThreadItem.self, from: encoded) == item)
            let malformed = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
            var wrong = try #require(malformed)
            wrong["rcVisual"] = ["digest": "not-a-digest", "title": "Chart"]
            let badData = try JSONSerialization.data(withJSONObject: wrong)
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(CodexAppServerV2.ThreadItem.self, from: badData)
            }
        }
    }

    @Test func placementInAnotherTurnCannotHideANewPublication() throws {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        state.merge(history(items: [.agentMessage(id: "prior", text: embed)], turnID: "prior"))
        state.apply(try event("item/completed", item: publication("dynamicToolCall"), ordinal: 1))
        #expect(ConversationProjection.project(state).items.map(\.id).contains("published-visual-publication"))
    }

    @Test(arguments: ["mcpToolCall", "dynamicToolCall"], ["👩‍💻 Plan", "\u{FEFF}"])
    func publisherTitlesSurviveWithoutClientRevalidation(type: String, title: String) throws {
        let item = try publication(type, title: title)
        #expect(item.publishedVisual?.title == title)
        let encoded = try JSONEncoder().encode(item)
        #expect(try JSONDecoder().decode(CodexAppServerV2.ThreadItem.self, from: encoded) == item)
    }

    @Test(arguments: ["mcpToolCall", "dynamicToolCall"])
    func sameTitleRevisionReplacesOnlyItsEarlierAutomaticRow(type: String) throws {
        let draft = try publication(type, id: "draft")
        let fixed = try publication(type, id: "fixed", referenceDigest: String(repeating: "b", count: 64))
        let other = try publication(type, id: "other", title: "Other")
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        state.merge(history(items: [draft, other, fixed], status: .completed))
        let rows = ConversationProjection.project(state).items.map(\.id)
        #expect(!rows.contains("published-visual-draft"))
        #expect(rows.contains("published-visual-fixed"))
        #expect(rows.contains("published-visual-other"))
        let first = ConversationProjection.project(state)
        #expect(first.visuals.visual(titled: "Chart")?.versions.map(\.itemID) == ["draft", "fixed"])
        let later = try publication(type, id: "again", referenceDigest: String(repeating: "c", count: 64))
        state.merge(.fixture(wire: entries([later], turnID: "later") + entries([draft, other, fixed], turnID: "turn"),
                             turns: [summary("later", status: .completed), summary("turn", status: .completed)]))
        let next = ConversationProjection.project(state)
        let placements = next.items.compactMap { if case .visual(let row) = $0 { row } else { nil } }
        #expect(placements.first { $0.itemID == "fixed" }?.placement == .earlier)
        #expect(placements.first { $0.itemID == "again" }?.placement == .latest)
        #expect(placements.first { $0.itemID == "other" }?.placement == .latest)
    }

    @Test func partialWindowFoldsOnlyLoadedVersionsAfterEvictingTheTail() throws {
        let first = try publication("mcpToolCall", id: "first")
        let second = try publication("mcpToolCall", id: "second", referenceDigest: String(repeating: "b", count: 64))
        let tail = try publication("mcpToolCall", id: "tail", referenceDigest: String(repeating: "c", count: 64))
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        state.merge(history(items: [tail], turnID: "tail-turn", status: .completed))
        #expect(ConversationProjection.project(state).visuals.coversNewestHistory)
        #expect(ConversationProjection.project(state).visuals.isComplete)
        #expect(ConversationProjection.project(state).visuals.visual(titled: "Chart")?.latest.itemID == "tail")
        let window = GatewayHistoryService.ConversationSnapshot.fixture(
            wire: entries([second], turnID: "second-turn") + entries([first], turnID: "first-turn"),
            turns: [summary("second-turn", status: .completed), summary("first-turn", status: .completed)],
            newer: "next-page", placement: .reset, base: state.window)
        state.merge(window)
        let snapshot = ConversationProjection.project(state)
        #expect(!snapshot.visuals.coversNewestHistory)
        #expect(!snapshot.visuals.isComplete)
        #expect(snapshot.visuals.visual(titled: "Chart")?.versions.map(\.itemID) == ["first", "second"])
        let rows = snapshot.items.compactMap { if case .visual(let row) = $0 { row } else { nil } }
        #expect(rows.map(\.itemID) == ["first", "second"])
        #expect(rows.map(\.placement) == [.earlier, .latest])
    }

    @Test func catalogIsCompleteOnlyOnceHistoryReachesItsVerifiedTailAndItsStart() throws {
        var live = ConversationState(conversationID: UUID(), threadID: "thread")
        live.apply(try event("item/started", item: try publication("mcpToolCall", id: "live"), ordinal: 1))
        #expect(ConversationProjection.project(live).visuals.visual(titled: "Chart") != nil)
        #expect(!ConversationProjection.project(live).visuals.isComplete)

        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        state.merge(.fixture(wire: entries([try publication("mcpToolCall", id: "tail")], turnID: "tail-turn"),
                             turns: [summary("tail-turn", status: .completed)], older: "previous-page"))
        var memo = ConversationProjection.Memo()
        let partial = ConversationProjection.project(state, memo: &memo).visuals
        #expect(partial.coversNewestHistory && !partial.isComplete)

        state.merge(.fixture(wire: entries([try publication("mcpToolCall", id: "first", title: "Plan")], turnID: "first-turn"),
                             turns: [summary("first-turn", status: .completed)],
                             placement: .older("previous-page"), base: state.window))
        let complete = ConversationProjection.project(state, memo: &memo).visuals
        #expect(complete.isComplete)
        #expect(complete.visuals.map(\.title) == ["Plan", "Chart"])
    }

    @Test func textDeltaReusesSettledVisualRowsAndTheirCatalog() throws {
        var state = ConversationState(conversationID: UUID(), threadID: "thread")
        state.merge(history(items: [try publication("mcpToolCall", id: "first")],
                            turnID: "published", status: .completed))
        state.apply(try event("item/started", item: .agentMessage(id: "answer", text: "Before"), ordinal: 2))
        var memo = ConversationProjection.Memo()
        let before = ConversationProjection.project(state, memo: &memo)
        state.apply(try agentDelta(" after"))
        let after = ConversationProjection.project(state, memo: &memo)
        #expect(after.messages.last?.text == "Before after")
        #expect(memo.projectedTurnCount == 1)
        #expect(after.visuals == before.visuals)
        #expect(after.items.filter { if case .visual = $0 { true } else { false } }
            == before.items.filter { if case .visual = $0 { true } else { false } })
    }

}
