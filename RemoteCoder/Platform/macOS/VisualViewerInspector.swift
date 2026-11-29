#if os(macOS)
import SwiftUI

struct VisualViewerInspector: View {
    let screen: ChatScreenModel

    var body: some View {
        Group { viewerContent }.htmlVisualEnvironment()
    }

    @ViewBuilder private var viewerContent: some View {
        if let presented = screen.viewer.presented, let selection = presented.selection(in: screen.visuals) {
            VStack(spacing: 0) {
                HStack {
                    Button("Close", systemImage: "chevron.down") { screen.viewer.close() }
                        .labelStyle(.iconOnly)
                    Spacer()
                    if selection.visual.versions.count > 1 || !screen.visuals.coversNewestHistory {
                        AppMenu {
                            Button(screen.visuals.coversNewestHistory ? "Latest" : "Newest loaded") {
                                screen.viewer.show(version: nil)
                            }
                            ForEach(Array(selection.visual.earlier.enumerated()), id: \.element) { index, version in
                                Button("Version \(index + 1)") { screen.viewer.show(version: version) }
                            }
                        } label: {
                            Label(selection.visual.title, systemImage: "chevron.down")
                                .lineLimit(1)
                        }
                    } else { Text(selection.visual.title).scaledFont(.headline).lineLimit(1) }
                    Spacer()
                    let pointing = presented.pointing
                    Button("Point", systemImage: pointing ? "scope" : "viewfinder") {
                        screen.viewer.setPointing(!pointing)
                        HapticService.shared.play(pointing ? .toggleOff : .toggleOn)
                    }
                    .labelStyle(.iconOnly)
                    .tint(pointing ? .accentColor : .secondary)
                    .accessibilityAddTraits(pointing ? .isSelected : [])
                    VisualShare(documents: screen.htmlVisualDocuments, version: selection.version, title: selection.visual.title)
                }
                .padding(12)
                .buttonStyle(.borderless)
                VisualViewerContent(screen: screen, visual: presented.visual, version: selection.version,
                                    pointing: presented.pointing)
            }
        }
    }
}
#endif
