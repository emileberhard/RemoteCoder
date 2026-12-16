import SwiftUI

struct VisualsPill: View {
    static let transitionSource = "visuals-pill"

    let catalog: VisualCatalog
    let isExpanded: Bool
    let action: () -> Void

    var body: some View {
        StatusPill(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "rectangle.on.rectangle")
                Text("\(catalog.visuals.count)\(catalog.isComplete ? "" : "+")")
            }
            .monospacedDigit()
        }
        .chromeTransitionSource(Self.transitionSource)
        .accessibilityLabel(label)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint(isExpanded ? "Hides visuals" : "Shows visuals")
        .accessibilityIdentifier("open-visuals")
    }

    private var label: String {
        let count = catalog.visuals.count
        if !catalog.isComplete { return count == 1 ? "At least 1 visual" : "At least \(count) visuals" }
        return count == 1 ? "1 visual" : "\(count) visuals"
    }
}

struct VisualList: View {
    let catalog: VisualCatalog
    let onOpen: (_ title: String, _ source: String) -> Void

    var body: some View {
        StatusPanelList {
            ForEach(catalog.visuals.reversed()) { visual in
                VisualListRow(visual: visual, isComplete: catalog.isComplete, onOpen: onOpen)
            }
        }
    }
}

private struct VisualListRow: View {
    let visual: Visual
    let isComplete: Bool
    let onOpen: (_ title: String, _ source: String) -> Void

    var body: some View {
        Button { onOpen(visual.title, VisualsPill.transitionSource) } label: {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.on.rectangle")
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(visual.title)
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                    if !visual.earlier.isEmpty {
                        Text("\(visual.earlier.count + 1)\(isComplete ? "" : "+") versions")
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(.rect)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 0.99, pressedOpacity: 0.7))
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the visual")
        .accessibilityIdentifier("visual-\(visual.title)")
    }
}
