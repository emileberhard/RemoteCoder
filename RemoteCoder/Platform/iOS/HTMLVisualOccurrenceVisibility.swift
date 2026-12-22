import SwiftUI

struct HTMLVisualOccurrenceVisibility: ViewModifier {
    @Binding var isVisible: Bool
    @Environment(\.transcriptScroll) private var transcript

    func body(content: Content) -> some View {
        if let transcript {
            content.onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                let shown = transcript.shows(frame)
                if shown != isVisible { isVisible = shown }
            }
        } else {
            content.onScrollVisibilityChange(threshold: 0.01) { isVisible = $0 }
        }
    }
}
