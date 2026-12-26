import Foundation
import Testing
@testable import RemoteCoder

@MainActor
struct AgentInspectorTests {
    @Test func parentRosterReusesTheExactOwnersModelAndRejectsLateSelections() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let source = try #require(fixture.workspace.screen(for: fixture.mini.id))
        let child = try #require(fixture.workspace.screen(for: fixture.book.id))
        source.setActiveSessionID("parent")
        let cached = try #require(source.conversationAgents)
        var header = try fixture.thread("worker", updatedAt: 12)
        header.agentRelation = .init(parentHostID: source.hostID, parentThreadId: "parent", parentAccountId: nil, agentId: "worker")
        child.activeConversation = header
        child.setActiveSessionID(header.id)
        let parent = try #require(child.agentParent)
        let family = try #require(AgentParentRoster(parent: parent, owner: source.target))
        #expect(family.model(for: parent, owner: source.target) === cached)
        #expect(AgentParentRoster(parent: parent, owner: child.target) == nil)
        #expect(family.model(for: parent, owner: child.target) == nil)
        #expect(family.model(for: .init(hostID: source.hostID, threadID: "different"), owner: source.target) == nil)
        #expect(child.conversationAgents?.address == child.openAddress)
    }

    @Test func cachedRemoteAgentCanOpenWithoutOfferingStaleOrUnroutableMutations() async throws {
        let fixture = await WorkspaceFixture()
        defer { await fixture.cleanUp() }
        let parent = ConversationAddress(hostID: fixture.mini.id, threadID: "parent")
        let child = ConversationAddress(hostID: fixture.book.id, threadID: "worker")
        let agent = ConversationAgent(id: "worker", parentId: nil, ownerThreadId: "parent", threadId: "worker", title: "Worker",
                                      model: nil, state: .working, capabilities: .init(openConversation: true, stop: true),
                                      executionId: "run", lastActiveAt: nil, ownerHostId: child.hostID)
        let local = ClusterCoverage(hostId: parent.hostID, name: nil, state: .ok)
        let current = AgentRowActions(agent: agent, parent: parent,
                                      coverage: [local, .init(hostId: child.hostID, name: nil, state: .ok)], workspace: fixture.workspace)
        #expect(current.open == child)
        #expect(current.move == child)
        #expect(current.canStop)
        let stale = AgentRowActions(agent: agent, parent: parent,
                                    coverage: [local, .init(hostId: child.hostID, name: nil, state: .unreachable)], workspace: fixture.workspace)
        #expect(stale.open == child)
        #expect(stale.move == nil)
        #expect(!stale.canStop)
        var removed = agent
        removed.ownerHostId = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000003"))
        let unavailable = AgentRowActions(agent: removed, parent: parent, coverage: [local], workspace: fixture.workspace)
        #expect(unavailable.open == nil)
        #expect(unavailable.move == nil)
        #expect(!unavailable.canStop)
    }
}
