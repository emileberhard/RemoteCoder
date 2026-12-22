import SwiftUI
import UIKit

struct HTMLVisualOccurrenceVisibility: ViewModifier {
    @Binding var isVisible: Bool
    @Environment(\.transcriptScroll) private var container
    @Environment(\.transcriptRowVisibility) private var rowVisibility

    func body(content: Content) -> some View {
        if container != nil {
            content.onChange(of: rowVisibility?.isVisible == true, initial: true) { _, visible in isVisible = visible }
        } else if UIDevice.current.userInterfaceIdiom == .phone {
            content.onScrollVisibilityChange(threshold: 0.01) { isVisible = $0 }
        } else {
            content.onAppear { isVisible = true }.onDisappear { isVisible = false }
        }
    }
}
