import SwiftUI

struct HTMLVisualOccurrenceVisibility: ViewModifier {
    @Binding var isVisible: Bool
    @State private var frame = CGRect.zero
    @Environment(\.transcriptScroll) private var transcript

    func body(content: Content) -> some View {
        if let transcript {
            content
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame = $0; update(in: transcript) }
                .onChange(of: transcript.visibility.readingHeight) { update(in: transcript) }
        } else {
            content.onScrollVisibilityChange(threshold: 0.01) { isVisible = $0 }
        }
    }

    private func update(in transcript: TranscriptScrollContainer) {
        let shown = transcript.shows(frame)
        if shown != isVisible { isVisible = shown }
    }
}
