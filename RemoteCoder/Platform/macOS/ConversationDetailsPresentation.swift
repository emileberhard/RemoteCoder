#if os(macOS)
import SwiftUI

enum ConversationInspectorContent: String {
    case details, agents, changeReview
}

struct ConversationDetailsPresentation: ViewModifier {
    let screen: ChatScreenModel
    let workspace: ChatWorkspaceModel
    let window: ChatWindowModel
    let onOpenAgent: (ConversationAddress) -> Void
    @Binding var isPresented: Bool
    @Binding var selection: ConversationInspectorContent
    let reviews: ReviewPresentation
    let reviewChanges: () -> Void
    let onAddReviewComments: (String) -> Bool

    func body(content: Content) -> some View {
        content.inspector(isPresented: $isPresented) {
            VStack(spacing: 0) {
                if screen.viewer.presented != nil {
                    VisualViewerInspector(screen: screen).htmlVisualEnvironment()
                } else {
                    Picker("Inspector", selection: $selection) {
                        Text("Details").tag(ConversationInspectorContent.details)
                        Text("Agents").tag(ConversationInspectorContent.agents)
                        Text("Changes").tag(ConversationInspectorContent.changeReview)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(12)
                    .accessibilityIdentifier("inspector-mode")
                    Divider()
                    switch selection {
                    case .details:
                        ConversationInspector(screen: screen)
                    case .agents:
                        AgentInspector(screen: screen, workspace: workspace, navigationAddress: window.navigationAddress, onOpen: onOpenAgent)
                    case .changeReview:
                        changes
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .inspectorColumnWidth(min: ChatColumnFit.inspectorMinimum, ideal: 380, max: 1_000)
        }
        .onDisappear { reviews.model?.stop() }
    }

    @ViewBuilder private var changes: some View {
        if let model = reviews.visibleReview(for: screen) {
            if let open = reviews.file {
                ChangedFileView(model: model, footprint: open.footprint, fileID: open.file, show: reviews.show,
                                canAddComments: screen.acceptsReviewComments, onAddComments: onAddReviewComments, close: nil)
            } else {
                ChangeReviewView(model: model, remoteHomePath: screen.target.remoteHomePath,
                                 canAddComments: screen.acceptsReviewComments, onAddComments: onAddReviewComments)
            }
        } else if screen.canReviewChanges {
            VStack(spacing: 12) {
                if screen.changes.isVisible, let edits = screen.changes.edits {
                    if !edits.files.isEmpty { ChangeReviewSummary(totals: edits.totals) }
                    Button("Review This Turn", action: reviewChanges)
                } else {
                    Button("Review Whole Chat", action: reviewChanges)
                }
            }
            .padding()
            .frame(maxHeight: .infinity)
        } else {
            ContentUnavailableView(screen.activeSessionID == nil ? "No Conversation" : "Changes Unavailable",
                                   systemImage: "plus.forwardslash.minus")
        }
    }
}

private struct ConversationInspector: View {
    let screen: ChatScreenModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(screen.target.hostDisplayName, systemImage: "desktopcomputer")
                        .scaledFont(.headline)
                    Text(folder)
                        .scaledFont(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Folder, \(folder)")
                }
                .textSelection(.enabled)
                Divider()
                let settings = self.settings
                field("Model", settings.model)
                field("Reasoning", settings.reasoning)
                if let usage = screen.contextWindowUsage {
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("Context") { Text(usage.usedFraction, format: .percent.precision(.fractionLength(0))) }
                        Gauge(value: usage.usedFraction) { Text("Context window") }
                            .gaugeStyle(.accessoryLinearCapacity)
                            .labelsHidden()
                            .accessibilityHidden(true)
                        Text("\(usage.usedTokens.formatted()) of \(usage.availableTokens.formatted()) tokens")
                            .scaledFont(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    field("Context", "Unknown")
                }
                if !screen.visuals.visuals.isEmpty {
                    Divider()
                    Text("Visuals")
                        .scaledFont(.headline)
                        .accessibilityAddTraits(.isHeader)
                    LazyVStack(spacing: 0) {
                        ForEach(screen.visuals.visuals.reversed()) { visual in
                            VisualListRow(visual: visual, isComplete: screen.visuals.isComplete, onOpen: screen.openLatestVisual)
                        }
                    }
                }
            }
            .padding(16)
            .scaledFont(.body)
        }
    }

    private func field(_ title: LocalizedStringKey, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value)
                .textSelection(.enabled)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var folder: String {
        guard let path = screen.conversationDirectory else { return screen.activeSessionID == nil ? "Not chosen" : "Unknown" }
        return WorkingDirectoryPathFormatter.displayPath(path, remoteHomePath: screen.target.remoteHomePath)
    }

    private var settings: (model: String, reasoning: String) {
        if screen.isLoadingConversationSettings { return ("Loading…", "Loading…") }
        guard screen.areConversationSettingsReady, let model = screen.selectedModel else { return ("Unknown", "Unknown") }
        return (model.displayName, screen.reasoningSelection.label)
    }
}
#endif
