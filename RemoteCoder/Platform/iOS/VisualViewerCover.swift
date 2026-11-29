#if os(iOS)
import SwiftUI

struct VisualViewerCover: View {
    let screen: ChatScreenModel
    let source: String?
    let composer: Composer
    @State private var inputFocused = false
    @State private var presentations = ComposerPresentations()
    @Namespace private var composerNamespace

    struct Composer {
        let modelOptions: [ModelOption]
        let onSelectModel: (ModelOption) -> Void
        let onSend: (ChatScreenModel) async -> Bool
        let onQueue: (ChatScreenModel) async -> Bool
        let onCancelFocus: () -> Void
        let onOpenPendingQuestion: () -> Void
    }

    var body: some View {
        NavigationStack {
            Group {
                if let selection = screen.viewer.resolve(in: screen.visuals) {
                    VisualViewerContent(screen: screen, version: selection.version)
                        .ignoresSafeArea(.container, edges: .bottom)
                        .navigationTitle(selection.visual.title)
                        .toolbar { toolbar(selection.visual, shown: selection.version) }
                }
            }
            .toolbar(removing: .title)
            .toolbarTitleDisplayMode(.inline)
            .background { ThemedAppBackground() }
            .safeAreaBar(edge: .bottom) { composerBar }
        }
        .htmlVisualEnvironment()
        .environment(\.surfaceVisibility, SurfaceVisibility())
        .modifier(ChatScreenAlerts(screen: screen, isBlocked: false))
        .chromeZoomTransition(source)
        .chatPresentationDiagnostics("cover-visual")
    }

    @ToolbarContentBuilder
    private func toolbar(_ visual: Visual, shown: VisualVersion) -> some ToolbarContent {
        ToolbarItem(placement: .appLeading) {
            Button("Close", systemImage: "xmark", role: .close) { screen.viewer.close() }
                .appIconButtonFeedback()
                .accessibilityIdentifier("visual-viewer-close")
        }
        ToolbarItemGroup(placement: .appTrailing) {
            if visual.versions.count > 1 || !screen.visuals.coversNewestHistory {
                AppMenu(trigger: .toolbarItem) {
                    Picker("Version", selection: Binding(get: { screen.viewer.presented?.pinnedVersion },
                                                         set: { screen.viewer.show(version: $0) })) {
                        Text(screen.visuals.coversNewestHistory ? "Latest" : "Newest loaded").tag(VisualVersion?.none)
                        ForEach(Array(visual.earlier.enumerated()), id: \.element) { index, version in
                            Text("Version \(index + 1)").tag(Optional(version))
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("Version", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                }
                .accessibilityIdentifier("visual-viewer-versions")
            }
            Toggle("Point", systemImage: "scope", isOn: Binding(
                get: { screen.viewer.presented?.pointing == true },
                set: { pointing in
                    screen.viewer.setPointing(pointing)
                    HapticService.shared.play(pointing ? .toggleOn : .toggleOff)
                }))
                .accessibilityIdentifier("visual-viewer-point")
            VisualShare(documents: screen.htmlVisualDocuments, version: shown, title: visual.title)
        }
    }

    private func followLatest(after sent: Bool) -> Bool {
        if sent { screen.viewer.show(version: nil) }
        return sent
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
                onSend: { await followLatest(after: composer.onSend($0)) },
                onQueue: { await followLatest(after: composer.onQueue($0)) },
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
#endif
