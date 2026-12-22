import SwiftUI

struct ChatComposerInset: View {
    let screen: ChatScreenModel
    let workspace: ChatWorkspaceModel
    let window: ChatWindowModel
    let actions: ChatScreenActions
    let focus: ComposerFocus
    let presentations: ComposerPresentations
    let namespace: Namespace.ID
    let fileImportRequest: Int
    let safeAreaOverlap: CGFloat

    var body: some View {
        VStack(spacing: 6) {
            if screen.acceptsConversationInput {
                if let source = screen.shownDraftForkSource {
                    Button {
                        actions.selectConversation(source)
                    } label: {
                        Label("Fork draft", systemImage: "arrow.triangle.branch")
                            .scaledFont(.footnote.weight(.medium))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 30)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(ResponsiveButtonStyle(feedback: .iconPress, pressedScale: 0.96, pressedOpacity: 0.9))
                    .appGlass(in: .capsule)
                    .tooltip("Open the original conversation")
                    .accessibilityHint("Opens the original conversation")
                }
                ChatComposerView(
                    screen: screen,
                    focus: focus,
                    presentations: presentations,
                    onCancelComposerFocus: window.cancelComposerFocus,
                    onOpenVoiceMode: voiceModeOpener,
                    namespace: namespace,
                    showsSettings: true,
                    onOpenPendingQuestion: {
                        guard let prompt = screen.pendingQuestion else { return }
                        actions.reveal(question: prompt)
                    },
                    modelOptions: workspace.modelOptions(for: screen),
                    onSelectModel: { workspace.selectModel($0) },
                    onSend: workspace.send,
                    onQueue: workspace.queue,
                    fileImportRequest: fileImportRequest
                )
            } else if screen.activeConversation?.acceptsDirectInput == false {
                SubagentControls(screen: screen, workspace: workspace, onViewQuestion: actions.reveal(question:),
                                 onAskParent: actions.askAgentParent(at:))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        #if os(macOS)
        .padding(.bottom, 8)
        #else
        .padding(.bottom, focus.wrappedValue ? 8 : -safeAreaOverlap)
        #endif
        .scaledFrame(maxWidth: ReadableContentWidth.composer)
        .frame(maxWidth: .infinity, alignment: .center)
        #if os(iOS)
        .chatLayoutDiagnostics("composer")
        #endif
    }

    private var voiceModeOpener: (() -> Void)? {
        #if os(iOS)
        let supportsVoice = screen.openThreadID.map { screen.target.supports(.voice, threadID: $0) }
            ?? screen.target.supports(.voice, provider: screen.currentAgentProvider)
        guard supportsVoice else { return nil }
        return actions.openVoiceMode
        #else
        return nil
        #endif
    }
}
