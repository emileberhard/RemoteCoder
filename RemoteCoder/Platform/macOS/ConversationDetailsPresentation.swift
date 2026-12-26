#if os(macOS)
import SwiftUI

enum ConversationInspectorContent: String {
    case details, changeReview, visual
}

struct ConversationDetailsPresentation: ViewModifier {
    let workspace: ChatWorkspaceModel
    let screen: ChatScreenModel
    @Binding var inspector: ConversationInspectorContent?
    let reviews: ReviewPresentation
    let onAddReviewComments: (String) -> Bool

    func body(content: Content) -> some View {
        content.inspector(isPresented: Binding(get: { inspector != nil }, set: { if !$0 { inspector = nil } })) {
            switch inspector {
            case .visual:
                VisualViewerInspector(screen: screen)
                    .inspectorColumnWidth(min: 360, ideal: 560, max: 1_000)
            case .changeReview:
                if let model = reviews.model {
                    VStack(spacing: 0) {
                        if let open = reviews.file {
                            ChangedFileView(model: model, footprint: open.footprint, fileID: open.file, show: reviews.show,
                                            canAddComments: screen.acceptsReviewComments, onAddComments: onAddReviewComments, close: nil)
                        } else {
                            ChangeReviewView(model: model, remoteHomePath: screen.target.remoteHomePath,
                                             canAddComments: screen.acceptsReviewComments, onAddComments: onAddReviewComments)
                        }
                    }
                    .inspectorColumnWidth(min: 360, ideal: 560, max: 1_000)
                    .onDisappear { model.stop() }
                }
            case .details, nil:
                ConversationInspector(workspace: workspace, screen: screen)
                    .inspectorColumnWidth(min: 240, ideal: 300, max: 420)
            }
        }
    }
}

private struct ConversationInspector: View {
    let workspace: ChatWorkspaceModel
    let screen: ChatScreenModel

    var body: some View {
        NavigationStack {
            Form {
                Section("Conversation") {
                    LabeledContent("Host", value: screen.target.hostDisplayName)
                    LabeledContent("Folder") {
                        Text(folder).textSelection(.enabled)
                    }
                    LabeledContent("Model", value: settings.model)
                    LabeledContent("Reasoning", value: settings.reasoning)
                    LabeledContent("Context", value: context)
                }
            }
            .formStyle(.grouped)
        }
    }

    private var folder: String {
        guard let path = screen.workingDirectory else { return "Not chosen" }
        return WorkingDirectoryPathFormatter.displayPath(path, remoteHomePath: screen.target.remoteHomePath)
    }

    private var settings: (model: String, reasoning: String) {
        if screen.isLoadingConversationSettings { return ("Loading…", "Loading…") }
        guard screen.areConversationSettingsReady, let model = screen.selectedModel else { return ("Unknown", "Unknown") }
        return (model.displayName, screen.reasoningSelection.label)
    }

    private var context: String {
        guard let usage = screen.contextWindowUsage else { return "Unknown" }
        return "\(usage.usedPercent)% · \(usage.tokensText)"
    }
}
#endif
