#if os(macOS)
import AppKit
import SwiftUI

enum ComposerMetrics {
    static let surfaceRadius: CGFloat = 15
    static let iconSize: CGFloat = 15
    static let actionDiameter: CGFloat = 22
    static let sendGlyphSize: CGFloat = 12
    static let stopGlyphSize: CGFloat = 9
    static let recordStopGlyphSize: CGFloat = 10
    static let workingIndicatorSize: ControlSize = .small
    static let attachmentTileHeight: CGFloat = 48
    static let removeBadgeDiameter: CGFloat = 16
}

struct ComposerSurface: ViewModifier {
    let focus: ComposerFocus
    let radius: CGFloat
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let focused = appearsActive && focus.wrappedValue
        let increased = contrast == .increased
        return content
            .background(Color(nsColor: .textBackgroundColor), in: shape)
            .overlay {
                shape.strokeBorder(increased ? Color.primary.opacity(0.65) : .appHairline, lineWidth: increased ? 1.5 : 1)
                    .overlay {
                        shape.strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: increased ? 3 : 2)
                            .opacity(focused ? 1 : 0)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: focused)
                    }
                    .allowsHitTesting(false)
            }
    }
}
#endif
