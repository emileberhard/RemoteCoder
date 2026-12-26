#if os(macOS)
import SwiftUI

struct VisualViewerInspector: View {
    let screen: ChatScreenModel

    var body: some View {
        if let presented = screen.viewer.presented, let selection = presented.selection(in: screen.visuals) {
            HStack(spacing: 10) {
                Button("Close Visual", systemImage: "xmark", action: screen.closeVisual)
                    .help("Close visual")
                    .accessibilityIdentifier("visual-viewer-close")
                Text(selection.visual.title)
                    .scaledFont(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(selection.visual.title)
                Spacer(minLength: 0)
                VisualVersionMenu(screen: screen, visual: selection.visual, pinnedVersion: presented.pinnedVersion)
                    .help("Choose version")
                VisualPointToggle(viewer: screen.viewer, pointing: presented.pointing)
                    .toggleStyle(.button)
                    .help("Point at the visual")
                VisualShare(documents: screen.htmlVisualDocuments, version: selection.version, title: selection.visual.title)
                    .help("Share visual")
            }
            .padding(12)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            Divider()
            VisualViewerContent(screen: screen, visual: presented.visual, version: selection.version,
                                pointing: presented.pointing)
                .id(presented.visual)
        }
    }
}
#endif
