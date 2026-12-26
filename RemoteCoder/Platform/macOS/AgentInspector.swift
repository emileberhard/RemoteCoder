#if os(macOS)
import SwiftUI

struct AgentInspector: View {
    let screen: ChatScreenModel
    let workspace: ChatWorkspaceModel
    let navigationAddress: ConversationAddress?
    let onOpen: (ConversationAddress) -> Void
    @State private var parentRoster: AgentParentRoster?
    @State private var placement: ConversationAddress?
    @State private var refresh = 0
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let parent = screen.agentParent
        let owner = parent.flatMap { workspace.agentOwner($0.hostID) }
        let supported = parent.flatMap { owner?.supports(.agents, threadID: $0.threadID) } == true
        let siblings = supported ? parent.flatMap { address in
            parentRoster?.model(for: address, owner: owner) ?? owner?.recentConversations.agents(threadID: address.threadID)
        } : nil
        let direct = screen.conversationAgents
        List(selection: Binding(get: { navigationAddress }, set: select)) {
            if let parent {
                Section("Parent") {
                    parentRow(parent, owner: owner)
                }
                if let siblings {
                    roster(siblings, nested: false)
                } else if supported {
                    ProgressView().controlSize(.small).selectionDisabled()
                } else {
                    AgentNote(text: "Parent’s agents unavailable").selectionDisabled()
                }
            }
            if let direct {
                roster(direct, nested: parent != nil)
            } else if parent == nil {
                ContentUnavailableView(screen.openAddress == nil ? "No Conversation" : "Agents Unavailable",
                                       systemImage: "person.2")
                    .selectionDisabled()
            }
        }
        .listStyle(.inset)
        .accessibilityIdentifier("inspector-agents")
        .safeAreaBar(edge: .bottom) {
            if siblings != nil || direct != nil {
                HStack {
                    Spacer()
                    Button("Refresh Agents", systemImage: "arrow.clockwise") {
                        siblings?.invalidate()
                        direct?.invalidate()
                        refresh += 1
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh agents")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .sheet(item: $placement) { address in
            AgentPlacementPicker(agent: address, workspace: workspace)
                .chatPresentationDiagnostics("sheet-move-agent")
        }
        .task(id: ParentKey(parent: parent, target: owner.map(ObjectIdentifier.init), supported: supported)) {
            guard !Task.isCancelled else { return }
            parentRoster = AgentParentRoster(parent: parent, owner: owner)
        }
        .background {
            if let owner, let siblings {
                AgentRosterRefresh(model: siblings, target: owner, refresh: refresh)
                    .onChange(of: workspace.agentPlacementRevision) {
                        if scenePhase == .active { siblings.refreshAfterPlacement() }
                        else { siblings.invalidate() }
                    }
            }
            if let direct {
                AgentRosterRefresh(model: direct, target: screen.target, refresh: refresh)
            }
        }
    }

    private struct ParentKey: Equatable {
        let parent: ConversationAddress?
        let target: ObjectIdentifier?
        let supported: Bool
    }

    private func select(_ address: ConversationAddress?) {
        guard let address, address != navigationAddress else { return }
        onOpen(address)
    }

    private func parentRow(_ parent: ConversationAddress, owner: ChatTargetModel?) -> some View {
        let title = owner?.conversationList.header(id: parent.threadID)?.displayTitle
        return HStack(spacing: 8) {
            Image(systemName: "arrow.turn.up.left")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(title ?? "Parent Conversation")
                    .scaledFont(.body.weight(.medium))
                    .lineLimit(2)
                Text(owner?.hostDisplayName ?? "Host unavailable")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .tag(parent)
        .selectionDisabled(owner == nil)
        .accessibilityElement(children: .combine)
        .help(title ?? parent.threadID)
        .accessibilityIdentifier("inspector-agent-parent")
    }

    @ViewBuilder private func roster(_ model: ConversationAgentsModel, nested: Bool) -> some View {
        let roster = model.roster
        if model.hasRosterNotes {
            Section(nested ? "This Agent’s Coverage" : "Coverage") {
                AgentRosterNotes(model: model).selectionDisabled()
            }
        } else if !model.hasLoaded {
            ProgressView().controlSize(.small).selectionDisabled()
        } else if roster.count == 0 && !nested {
            Text("No Agents").foregroundStyle(.secondary).selectionDisabled()
        }
        if !roster.active.isEmpty {
            Section(nested ? "Delegated · Active" : "Active") { rows(roster.active, model: model) }
        }
        if !roster.done.isEmpty {
            Section(nested ? "Delegated · Done" : "Done") { rows(roster.done, model: model) }
        }
    }

    private func rows(_ agents: [ConversationAgent], model: ConversationAgentsModel) -> some View {
        ForEach(agents, id: \.identity) { agent in
            AgentRosterRow(agent: agent, model: model, workspace: workspace, placement: $placement, onOpen: onOpen)
        }
    }
}

@MainActor
struct AgentParentRoster {
    private let owner: ChatTargetModel
    private let model: ConversationAgentsModel

    init?(parent: ConversationAddress?, owner: ChatTargetModel?) {
        guard let parent, let owner, owner.hostID == parent.hostID, owner.acceptsWork,
              let model = owner.agents(threadID: parent.threadID) else { return nil }
        self.owner = owner
        self.model = model
    }

    func model(for parent: ConversationAddress, owner: ChatTargetModel?) -> ConversationAgentsModel? {
        guard self.owner === owner, self.owner.acceptsWork, model.address == parent else { return nil }
        return model
    }
}

private struct AgentRosterRefresh: View {
    let model: ConversationAgentsModel
    let target: ChatTargetModel
    let refresh: Int
    @Environment(\.scenePhase) private var scenePhase

    private struct Request: Equatable {
        let model: UUID
        let children: Set<String>
        let refresh: Int
    }

    var body: some View {
        let children = target.conversationActivity.childThreadIDs(of: model.threadID)
        let request = Request(model: model.id, children: children, refresh: refresh)
        Color.clear
            .task(id: scenePhase == .active ? request : nil) {
                guard !Task.isCancelled, scenePhase == .active, target.acceptsWork else { return }
                model.observeChildren(children)
                await model.refreshIfNeeded()
            }
    }
}
#endif
