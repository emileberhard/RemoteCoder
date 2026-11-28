#if os(iOS)
import SwiftUI

struct VisualViewerLayer: View {
    let screen: ChatScreenModel
    let source: CGRect?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    @GestureState private var drag: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            let bounds = proxy.frame(in: .global)
            let origin = source?.intersection(bounds)
            let frame = origin.flatMap { $0.isNull || $0.isEmpty ? nil : $0 }
            let collapsed = !expanded && !reduceMotion
            VisualViewer(screen: screen, dragToClose: dismissal)
                .background { ThemedAppBackground() }
                .clipShape(.rect(cornerRadius: collapsed ? 14 : 0))
                .scaleEffect(x: collapsed ? max(0.1, (frame?.width ?? bounds.width) / max(1, bounds.width)) : 1,
                             y: collapsed ? max(0.1, (frame?.height ?? bounds.height) / max(1, bounds.height)) : 1)
                .offset(x: collapsed ? (frame?.midX ?? bounds.midX) - bounds.midX : 0,
                        y: collapsed ? (frame?.midY ?? bounds.midY) - bounds.midY : drag)
                .opacity(expanded ? 1 : 0)
        }
        .onAppear {
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.35, dampingFraction: 0.85)) {
                expanded = true
            }
        }
        .transition(.opacity)
    }

    private var dismissal: AnyGesture<DragGesture.Value> {
        AnyGesture(DragGesture(minimumDistance: 12)
            .updating($drag) { value, progress, _ in progress = max(0, value.translation.height) }
            .onEnded { value in
                guard value.predictedEndTranslation.height > 110 else { return }
                HapticService.shared.play(.selection)
                withAnimation(.easeOut(duration: 0.2)) { screen.viewer.close() }
            })
    }
}
#endif
