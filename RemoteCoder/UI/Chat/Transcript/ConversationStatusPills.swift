import SwiftUI

enum StatusPanel: Hashable {
    case agents, visuals
}

struct ConversationStatusPills: View {
    let changes: ChangeSummaryModel?
    let agents: ConversationAgentsModel?
    let visuals: VisualCatalog
    let workspace: ChatWorkspaceModel
    @Binding var panel: StatusPanel?
    let onReviewChanges: () -> Void
    let onOpenAgent: (ConversationAddress) -> Void
    let onOpenVisual: (_ title: String, _ source: String) -> Void
    @InterfaceScaledMetric(relativeTo: .body) private var rosterGap: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            if let changes, let content = changes.content {
                ChangesPill(changes: changes, content: content, action: onReviewChanges)
                    .transition(pillTransition)
            }
            if let agents {
                SubagentsPill(roster: agents.roster, isExpanded: panel == .agents) { toggle(.agents) }
                    .layoutPriority(1)
                    .transition(pillTransition)
            }
            if !visuals.visuals.isEmpty {
                VisualsPill(catalog: visuals, isExpanded: panel == .visuals) { toggle(.visuals) }
                    .layoutPriority(1)
                    .transition(pillTransition)
            }
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) {
            Color.clear
                .frame(height: 0)
                .overlay(alignment: .bottom) {
                    Group {
                        switch panel {
                        case .agents:
                            if let agents { AgentRoster(model: agents, workspace: workspace, onOpen: onOpenAgent) }
                        case .visuals:
                            VisualList(catalog: visuals, onOpen: onOpenVisual)
                        case nil:
                            EmptyView()
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, rosterGap - StatusPillShape.hitMargin)
                    .transition(rosterTransition)
                }
        }
        .animation(AppControlMotion.move, value: changes?.content)
        .animation(AppControlMotion.move, value: agents != nil)
        .animation(AppControlMotion.move, value: visuals.visuals.isEmpty)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.28, dampingFraction: 0.9), value: panel)
    }

    private func toggle(_ shown: StatusPanel) {
        panel = panel == shown ? nil : shown
    }

    private var pillTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity)
    }

    private var rosterTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.97, anchor: .bottom).combined(with: .offset(y: 8)).combined(with: .opacity)
    }
}

enum StatusPillMetrics {
    static let rowHeight: CGFloat = 48
}

struct StatusPill<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label

    var body: some View {
        Button(action: action) {
            label
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .appGlass(in: .capsule)
                .padding(.vertical, StatusPillShape.hitMargin)
                .contentShape(.rect)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 0.97))
        .contextMenuPreviewShape(StatusPillShape())
    }
}

struct StatusPanelList<Content: View>: View {
    @ViewBuilder let content: Content
    @InterfaceScaledMetric(relativeTo: .body) private var maxHeight: CGFloat = 220
    @InterfaceScaledMetric(relativeTo: .body) private var maxWidth: CGFloat = 400

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(.vertical, 6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .appGlass(in: .rect(cornerRadius: 20, style: .continuous))
        .frame(maxWidth: maxWidth)
    }
}

private struct StatusPillShape: Shape {
    static let hitMargin: CGFloat = 8

    func path(in rect: CGRect) -> Path {
        Capsule().path(in: rect.insetBy(dx: 0, dy: Self.hitMargin))
    }
}

struct ChangesPill: View {
    @Environment(\.reviewPresentation) private var reviews
    @Bindable var changes: ChangeSummaryModel
    let content: ChangesPillContent
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        StatusPill(action: action) { face }
            .contextMenu {
                if changes.offersViews {
                    Button("Start From Now", systemImage: ChangesView.sinceSymbol, action: changes.countFromNow)
                    Section {
                        Picker("Compare", selection: $changes.selectedView) {
                            if content.view != .branch && content.view != .lastTurn {
                                Label(content.label ?? content.view.title, systemImage: content.view.systemImage)
                                    .tag(content.view)
                            }
                            Label(ChangesView.branch.title, systemImage: ChangesView.branch.systemImage)
                                .tag(ChangesView.branch)
                            Label(changes.turnTitle, systemImage: ChangesView.lastTurn.systemImage)
                                .tag(ChangesView.lastTurn)
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                }
            }
            .accessibilityHint("Shows changes")
            .accessibilityIdentifier("review-changes")
    }

    private var face: some View {
        ViewThatFits(in: .horizontal) {
            counts(compact: false)
            counts(compact: true)
        }
        .monospacedDigit()
        .contentTransition(reduceMotion ? .identity : .numericText())
    }

    private var branchLabel: String {
        if let summary = changes.summary, summary.workedIn.count == 1, let primary = summary.primary {
            return primary.source.title
        }
        return ChangeSource.branch.title
    }

    private func counts(compact: Bool) -> some View {
        HStack(spacing: 6) {
            Text(content.view == .lastTurn ? changes.turnTitle : content.label ?? branchLabel)
                .foregroundStyle(.secondary)
            if let model = reviews?.model, model.summary === changes, model.draftCount(for: nil) > 0 {
                Image(systemName: "text.bubble.fill").accessibilityLabel("Draft comments")
            }
            switch content.count {
            case .known(let totals):
                if let lines = totals.lines, lines.additions + lines.deletions > 0 {
                    DiffCounts(additions: lines.additions, deletions: lines.deletions, compact: compact)
                        .accessibilityLabel { diff in
                            FileCount(files: totals.files)
                            diff
                        }
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: "doc")
                        Text(totals.files, format: .number)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(FileCount(files: totals.files).text)
                }
            case .unknown:
                EmptyView()
            case .startMissing:
                Text("Start Not Found")
            }
        }
        .lineLimit(1)
    }
}
