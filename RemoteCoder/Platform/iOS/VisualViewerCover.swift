import SwiftUI

struct VisualViewerCover: View {
    let screen: ChatScreenModel
    let opened: VisualViewerModel.Presented
    let composer: Composer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var inputFocused = false
    @State private var presentations = ComposerPresentations()
    @State private var lastShown: Shown?
    @Namespace private var composerNamespace

    struct Composer {
        let modelOptions: [ModelOption]
        let onSelectModel: (ModelOption) -> Void
        let onSend: (ChatScreenModel) async -> Bool
        let onQueue: (ChatScreenModel) async -> Bool
        let onCancelFocus: () -> Void
        let onOpenPendingQuestion: () -> Void
    }

    private struct Shown: Equatable {
        let visual: Visual
        let version: VisualVersion
        let pinnedVersion: VisualVersion?
        let pointing: Bool
    }

    private var resolved: Shown? {
        guard let presented = screen.viewer.presented, presented.id == opened.id,
              let selection = presented.selection(in: screen.visuals) else { return nil }
        return Shown(visual: selection.visual, version: selection.version,
                     pinnedVersion: presented.pinnedVersion, pointing: presented.pointing)
    }

    private func composerVisible(for shown: Shown?) -> Bool {
        let voice = screen.target.voice
        let pinned = screen.composerAttachments.contains {
            $0.visualPin?.title.utf8.elementsEqual(opened.visual.title.utf8) == true
        }
        return shown?.pointing == true || voice.isRecording || voice.isTranscribing || pinned
    }

    var body: some View {
        let current = resolved
        let showsComposer = composerVisible(for: current ?? lastShown)
        NavigationStack {
            Group {
                if let shown = current ?? lastShown {
                    VisualViewerContent(screen: screen, visual: opened.visual, version: shown.version,
                                        pointing: shown.pointing)
                        .navigationTitle(shown.visual.title)
                        .toolbar { toolbar(shown) }
                }
            }
            .toolbarVisibility(.hidden, for: .navigationBar)
            .background { ThemedAppBackground() }
            .safeAreaBar(edge: .bottom) {
                VStack(spacing: 0) {
                    if showsComposer { composerBar.transition(.opacity) }
                }
                .animation(reduceMotion ? nil : .snappy, value: showsComposer)
            }
        }
        .htmlVisualEnvironment()
        .environment(\.surfaceVisibility, SurfaceVisibility())
        .modifier(ChatScreenAlerts(screen: screen, isBlocked: false))
        .chromeZoomTransition(opened.source)
        .chatPresentationDiagnostics("cover-visual")
        .onChange(of: current, initial: true) { _, current in
            if let current { lastShown = current }
        }
        .onChange(of: showsComposer) { _, shows in
            if !shows { inputFocused = false }
        }
    }

    @ToolbarContentBuilder
    private func toolbar(_ shown: Shown) -> some ToolbarContent {
        ToolbarItem(placement: .appBottom) {
            Button("Close", systemImage: "xmark", role: .close) { screen.closeVisual() }
                .appIconButtonFeedback()
                .accessibilityIdentifier("visual-viewer-close")
        }
        ToolbarSpacer(.flexible, placement: .appBottom)
        ToolbarItemGroup(placement: .appBottom) {
            VisualVersionMenu(screen: screen, visual: shown.visual, pinnedVersion: shown.pinnedVersion)
            VisualPointToggle(viewer: screen.viewer, pointing: shown.pointing)
            VisualShare(documents: screen.htmlVisualDocuments, version: shown.version, title: shown.visual.title)
        }
    }

    @ViewBuilder private var composerBar: some View {
        if screen.acceptsConversationInput {
            ChatComposerView(
                screen: screen,
                focus: $inputFocused,
                presentations: presentations,
                onCancelComposerFocus: composer.onCancelFocus,
                onOpenVoiceMode: nil,
                namespace: composerNamespace,
                showsSettings: false,
                onOpenPendingQuestion: composer.onOpenPendingQuestion,
                modelOptions: composer.modelOptions,
                onSelectModel: composer.onSelectModel,
                onSend: composer.onSend,
                onQueue: composer.onQueue,
                fileImportRequest: 0
            )
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 8)
            .scaledFrame(maxWidth: ReadableContentWidth.composer)
            .frame(maxWidth: .infinity)
        }
    }
}
