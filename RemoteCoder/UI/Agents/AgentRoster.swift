import SwiftUI

struct SubagentsPill: View {
    let roster: ConversationAgentRoster
    let isExpanded: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appEnergyPolicy) private var energyPolicy
    @Environment(\.surfaceVisibility) private var surfaceVisibility

    var body: some View {
        StatusPill(action: action) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "person.2.fill")
                    Text(roster.count, format: .number)
                }
                if roster.isWorking {
                    WorkingSymbol(systemName: "ellipsis", tint: .primary, isAnimating: animates)
                }
            }
        }
        .accessibilityLabel(roster.count == 1 ? "1 subagent" : "\(roster.count) subagents")
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint(isExpanded ? "Hides subagents" : "Shows subagents")
        .accessibilityIdentifier("open-agents")
    }

    private var animates: Bool {
        energyPolicy.animatesDecorations(sceneActive: scenePhase == .active, visible: surfaceVisibility.isVisible, reduceMotion: reduceMotion)
    }
}

struct AgentRoster: View {
    let model: ConversationAgentsModel
    let workspace: ChatWorkspaceModel
    let onOpen: (ConversationAddress) -> Void
    @State private var placement: ConversationAddress?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let roster = model.roster
        StatusPanelList {
            section("Active", roster.active)
            section("Done", roster.done)
            if model.hasRosterNotes {
                AgentRosterNotes(model: model)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }
        }
        .sheet(item: $placement) { address in
            AgentPlacementPicker(agent: address, workspace: workspace)
                .chatPresentationDiagnostics("sheet-move-agent")
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await model.refreshIfNeeded()
        }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, _ agents: [ConversationAgent]) -> some View {
        if !agents.isEmpty {
            Text(title)
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 2)
                .accessibilityAddTraits(.isHeader)
            ForEach(agents, id: \.identity) { agent in
                AgentRosterRow(agent: agent, model: model, workspace: workspace, placement: $placement, onOpen: onOpen)
            }
        }
    }
}

extension ConversationAgentsModel {
    var hasRosterNotes: Bool {
        error != nil || !warnings.isEmpty || coverage.contains { $0.state != .ok }
    }
}

struct AgentRosterNotes: View {
    let model: ConversationAgentsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ClusterCoverageStrip(coverage: model.coverage)
            if let error = model.error { AgentNote(text: error) }
            ForEach(model.warnings, id: \.self) { AgentNote(text: $0) }
        }
    }
}

extension ChatWorkspaceModel {
    func agentOwner(_ hostID: UUID) -> ChatTargetModel? {
        guard let owner = model(for: hostID), owner.hostID == hostID, owner.acceptsWork else { return nil }
        return owner
    }
}

@MainActor
struct AgentRowActions {
    let owner: ChatTargetModel?
    let open: ConversationAddress?
    let move: ConversationAddress?
    let canStop: Bool

    init(agent: ConversationAgent, parent: ConversationAddress, coverage: [ClusterCoverage], workspace: ChatWorkspaceModel) {
        let hostID = agent.ownerHostId ?? parent.hostID
        let owner = workspace.agentOwner(hostID)
        self.owner = owner
        let address = agent.address(localHostID: parent.hostID)
        open = agent.capabilities.openConversation && owner != nil ? address : nil
        let available = owner != nil && coverage.first(where: { $0.id == hostID })?.state == .ok
        move = available && agent.isStub != true ? address : nil
        canStop = available && agent.capabilities.stop
    }
}

struct AgentRosterRow: View {
    let agent: ConversationAgent
    let model: ConversationAgentsModel
    let workspace: ChatWorkspaceModel
    @Binding var placement: ConversationAddress?
    let onOpen: (ConversationAddress) -> Void
    @State private var failure: String?
    @State private var pending = false

    var body: some View {
        let actions = AgentRowActions(agent: agent, parent: model.address, coverage: model.coverage, workspace: workspace)
        let modelName = agent.model.map { actions.owner?.modelCatalog.configured(id: $0).model?.displayName ?? $0 }
        let row = VStack(alignment: .leading, spacing: 4) {
            #if os(macOS)
            HStack(spacing: 8) {
                AgentIdentityDot(key: agent.threadId ?? agent.identity)
                VStack(alignment: .leading, spacing: 3) {
                    Text(agent.title)
                        .scaledFont(.body.weight(.medium))
                        .lineLimit(2)
                    AgentStatusLabel(agent: agent, modelName: modelName)
                    HStack(spacing: 5) {
                        Text(actions.owner?.hostDisplayName ?? "Host unavailable")
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        time
                    }
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                AppMenu(trigger: .icon) {
                    menu(actions)
                } label: {
                    Label("Agent Actions", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .scaledFrame(width: 22, height: 22)
                        .contentShape(.rect)
                }
                .disabled(pending || (actions.open == nil && actions.move == nil && !actions.canStop))
                .help("Agent actions")
            }
            .padding(.vertical, 5)
            .contentShape(.rect)
            #else
            Button {
                if let address = actions.open { onOpen(address) }
            } label: {
                HStack(spacing: 10) {
                    AgentIdentityDot(key: agent.threadId ?? agent.identity)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(agent.title)
                            .scaledFont(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        AgentStatusLabel(agent: agent, modelName: modelName)
                    }
                    Spacer(minLength: 8)
                    if [.completed, .interrupted, .failed].contains(agent.state) { time }
                    if actions.open != nil {
                        Image(systemName: "chevron.right")
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .contentShape(.rect)
            }
            .buttonStyle(ResponsiveButtonStyle(feedback: nil, pressedScale: 0.99, pressedOpacity: 0.7))
            .disabled(actions.open == nil)
            .accessibilityElement(children: .combine)
            .accessibilityHint(actions.open != nil ? "Opens the subagent's conversation" : "")
            #endif
            if let failure { AgentNote(text: failure) }
        }
        .accessibilityIdentifier("agent-\(agent.identity)")
        .contextMenu { menu(actions) }
        #if os(macOS)
        if let address = actions.open {
            row.tag(address)
        } else {
            row.selectionDisabled()
        }
        #else
        row
        #endif
    }

    @ViewBuilder private var time: some View {
        if let at = agent.lastActiveAt {
            Text(Date(timeIntervalSince1970: TimeInterval(at)), format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
    }

    @ViewBuilder private func menu(_ actions: AgentRowActions) -> some View {
        #if os(macOS)
        if let address = actions.open {
            Button("Open Conversation", systemImage: "arrow.up.forward") { onOpen(address) }
        }
        #endif
        if let address = actions.move {
            Button("Move to Sidebar", systemImage: "sidebar.left") {
                run(actions) { try await workspace.moveAgent(address, under: nil) }
            }
            Button("Move Under…", systemImage: "person.2") {
                run(actions) { placement = address }
            }
        }
        if actions.canStop {
            Divider()
            Button("Stop Agent", systemImage: "stop.circle", role: .destructive) {
                run(actions) {
                    try await workspace.stopAgent(agent, in: model.address)
                    model.invalidate()
                    await model.refreshIfNeeded()
                }
            }
        }
    }

    private func run(_ actions: AgentRowActions, _ operation: @escaping @MainActor () async throws -> Void) {
        guard !pending else { return }
        pending = true
        failure = nil
        Task {
            defer { pending = false }
            guard let owner = actions.owner, workspace.agentOwner(owner.hostID) === owner,
                  model.agents.contains(agent), model.coverage.contains(where: { $0.id == owner.hostID && $0.state == .ok }) else {
                failure = "Agent changed. Refresh and try again."
                return
            }
            do {
                try await operation()
            } catch is CancellationError {
            } catch {
                HapticService.shared.play(.error)
                failure = error.localizedDescription
            }
        }
    }
}

private struct AgentStatusLabel: View {
    let agent: ConversationAgent
    let modelName: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appEnergyPolicy) private var energyPolicy
    @Environment(\.surfaceVisibility) private var surfaceVisibility

    var body: some View {
        HStack(spacing: 4) {
            if agent.state == .working {
                WorkingSymbol(systemName: "ellipsis", tint: .secondary,
                    isAnimating: energyPolicy.animatesDecorations(sceneActive: scenePhase == .active,
                        visible: surfaceVisibility.isVisible, reduceMotion: reduceMotion))
            }
            Text(agent.intentState.map(\.title) ?? agent.state.title)
            if let modelName {
                Text("· \(modelName)")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(modelName)
            }
        }
        .scaledFont(.caption)
        .foregroundStyle(tint)
        .lineLimit(1)
    }

    private var tint: Color {
        switch agent.state {
        case .waiting: .orange
        case .failed: .red
        case .working, .completed, .interrupted, .unknown, .removed: .secondary
        }
    }
}

struct AgentIdentityDot: View {
    let key: String
    @InterfaceScaledMetric(relativeTo: .body) private var size: CGFloat = 10

    var body: some View {
        Circle()
            .fill(Self.color(for: key))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    static func color(for key: String) -> Color {
        let palette: [Color] = [.blue, .green, .purple, .pink, .teal, .indigo]
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

struct AgentNote: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
    }
}

@MainActor
final class AgentConversationOpener {
    var hostID: UUID
    private let action: (ConversationAddress) -> Void

    private weak var workspace: ChatWorkspaceModel?

    func resolve(_ sender: AgentInput.Sender) -> ConversationAddress? {
        guard let host = workspace?.hostIDForConversationLink(sender.hostId) else { return nil }
        return ConversationAddress(hostID: host, threadID: sender.threadId)
    }

    func title(_ address: ConversationAddress) -> String? {
        workspace?.model(for: address.hostID)?.conversationList.threads.first { $0.id == address.threadID }?.displayTitle
    }

    func open(_ address: ConversationAddress) { action(address) }

    init(workspace: ChatWorkspaceModel, hostID: UUID, action: @escaping (ConversationAddress) -> Void) {
        self.workspace = workspace
        self.hostID = hostID
        self.action = action
    }

    func open(threadID: String) {
        action(ConversationAddress(hostID: hostID, threadID: threadID))
    }
}

extension EnvironmentValues {
    @Entry var agentConversationOpener: AgentConversationOpener? = nil
}
