#if DEBUG && os(iOS)
import SwiftUI

#Preview("Inline and earlier versions") {
    if let defaults = UserDefaults(suiteName: "RemoteCoder.VisualRowsPreview") {
        ChatComposerPreview(state: .visualRows, defaults: defaults)
    }
}

#Preview("Visual viewer with pins") {
    if let defaults = UserDefaults(suiteName: "RemoteCoder.VisualViewerPreview") {
        ChatComposerPreview(state: .visualViewer, defaults: defaults)
    }
}
#endif
