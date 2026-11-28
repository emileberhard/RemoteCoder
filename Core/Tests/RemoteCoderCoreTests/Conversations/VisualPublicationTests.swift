import Foundation
import Testing
@testable import RemoteCoderCore

struct VisualPublicationTests: ConversationHistoryFixtures {
    private let digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    private let hostID = UUID()
    private var embed: String { "![Chart](rc-visual:\(digest))" }

    private func publication(_ type: String, id: String = "publication", title: String = "Chart", referenceDigest: String? = nil) throws -> CodexAppServerV2.ThreadItem {
        let json = """
        {"type":"\(type)","id":"\(id)","server":"remotecoder","namespace":"remotecoder",
         "tool":"publish_visual","status":"completed","arguments":{},"success":true,
         "rcVisual":{"digest":"\(referenceDigest ?? digest)","title":"\(title)"}}
        """
        return try JSONDecoder().decode(CodexAppServerV2.ThreadItem.self, from: Data(json.utf8))
    }

    @Test(arguments: ["mcpToolCall", "dynamicToolCall"])
    func successfulPublicationIsVisibleWithoutAnAuthoredReplyAndSurvivesHistoryAndCheckpoint(type: String) throws {
        let item = try publication(type)
        var live = ConversationState(conversationID: UUID(), threadID: "thread", hostID: hostID)
        live.apply(try event("item/completed", item: item, ordinal: 1))
        live.apply(try GatewayEventFixture.turn(.object(["threadId": .string("thread"), "turn": .object([
            "id": .string("turn"), "status": .string("completed")])]), method: "turn/completed"))
        let snapshot = ConversationProjection.project(live)
        #expect(snapshot.items.map(\.id).contains("published-visual-publication"))
        #expect(snapshot.messages.isEmpty)
        #expect(!snapshot.items.contains { if case .turnOutcome = $0 { true } else { false } })
        #expect(snapshot.forkBoundaries.isEmpty)
        var historical = ConversationState(conversationID: live.conversationID, threadID: "thread", hostID: hostID)
        historical.merge(history(items: [item], status: .completed))
        #expect(ConversationProjection.project(historical).items.map(\.id) == snapshot.items.map(\.id))
        let stored = try JSONEncoder().encode(live.checkpoint)
        var restored = ConversationState(conversationID: live.conversationID, threadID: "thread", hostID: hostID)
        restored.restore(try JSONDecoder().decode(ConversationState.Checkpoint.self, from: stored))
        #expect(ConversationProjection.project(restored).items.map(\.id) == snapshot.items.map(\.id))
    }

    @Test func oldEmbedHasNoPlacementAuthority() throws {
        var state = ConversationState(conversationID: UUID(), threadID: "thread", hostID: hostID)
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
        var state = ConversationState(conversationID: UUID(), threadID: "thread", hostID: hostID)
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
        var state = ConversationState(conversationID: UUID(), threadID: "thread", hostID: hostID)
        state.merge(history(items: [draft, fixed, other], status: .completed))
        let rows = ConversationProjection.project(state).items.map(\.id)
        #expect(!rows.contains("published-visual-draft"))
        #expect(rows.contains("published-visual-fixed"))
        #expect(rows.contains("published-visual-other"))
        let first = ConversationProjection.project(state)
        #expect(first.visuals.visual(titled: "Chart")?.versions.map(\.itemID) == ["draft", "fixed"])
        let later = try publication(type, id: "again", referenceDigest: String(repeating: "c", count: 64))
        state.merge(history(items: [later], turnID: "later", status: .completed))
        let next = ConversationProjection.project(state)
        let placements = next.items.compactMap { if case .visual(let row) = $0 { row } else { nil } }
        #expect(placements.first { $0.itemID == "fixed" }?.placement == .earlier)
        #expect(placements.first { $0.itemID == "again" }?.placement == .latest)
        #expect(placements.first { $0.itemID == "other" }?.placement == .latest)
    }
}
