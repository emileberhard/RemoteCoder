#if os(macOS)
import SwiftUI

@MainActor
final class HTMLVisualFrameAnchor {
    var visualWindowFrame: CGRect? { nil }

    func transitionFrame(for rect: CGRect) -> HostFileTransition.Frame? { nil }
}

extension View {
    func htmlVisualFrameAnchor(_ anchor: HTMLVisualFrameAnchor) -> some View { self }
}
#endif
