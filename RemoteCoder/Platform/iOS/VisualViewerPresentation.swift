#if os(iOS)
import SwiftUI

struct VisualViewerPresentation<Composer: View>: ViewModifier {
    let screen: ChatScreenModel
    let namespace: Namespace.ID
    @ViewBuilder let composer: (Binding<Bool>, ComposerPresentations) -> Composer
    @State private var focus = false
    @State private var presentations = ComposerPresentations()

    func body(content: Content) -> some View {
        content
            .environment(\.visualZoomNamespace, namespace)
            .fullScreenCover(item: Binding(get: { screen.viewer.presented }, set: {
                if $0 == nil { screen.viewer.close() }
            })) { entry in
                VisualViewer(screen: screen)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if screen.acceptsConversationInput {
                            composer($focus, presentations)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 8)
                                .scaledFrame(maxWidth: ReadableContentWidth.composer)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .background { ThemedAppBackground() }
                    .navigationTransition(.zoom(sourceID: entry.sourceRowID, in: namespace))
                    .chatPresentationDiagnostics("cover-visual")
            }
    }
}
#endif
