import SwiftUI

struct HarnessSwitchDivider: View {
    let marker: HarnessSwitchMarker
    @InterfaceScaledMetric(relativeTo: .caption) private var labelHeight = 20.0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            line
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.swap").accessibilityHidden(true)
                Text(title).fixedSize(horizontal: false, vertical: true)
                if let coverage {
                    Text(coverage)
                        .foregroundStyle(marker.change.coverage == .complete ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.orange))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
            .layoutPriority(1)
            .frame(minHeight: labelHeight)
            line
        }
        .scaledFont(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, coverage].compactMap(\.self).joined(separator: ", "))
        .accessibilityIdentifier("transcript-\(marker.id)")
    }

    private var line: some View {
        Rectangle()
            .fill(.secondary.opacity(0.3))
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    private var title: String { "\(marker.change.provider.settingsTitle) · \(marker.change.model)" }

    private var coverage: String? {
        switch marker.change.coverage {
        case .native: nil
        case .complete: "Full context"
        case .partial: "Partial context"
        case .unavailable: "Earlier context unavailable"
        }
    }
}
