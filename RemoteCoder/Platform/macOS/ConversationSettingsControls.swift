#if os(macOS)
import SwiftUI

struct ConversationSettingsControls<Status: View>: View {
    let models: [ModelOption]
    @Binding var model: ModelOption
    @Binding var reasoning: ReasoningSelection
    @Binding var speed: ConversationSpeed?
    @ViewBuilder var status: Status

    @Environment(ModelPickerPreferences.self) private var preferences
    @Environment(\.interfaceScale) private var scale
    private var symbolHeight: CGFloat { ComposerMetrics.iconSize * scale }

    private var availableEfforts: [ReasoningEffort] {
        preferences.reasoningEfforts(for: model)
    }

    var body: some View {
        HStack(spacing: 2) {
            ConversationModelMenu(models: models, selection: $model)
                .menuIndicator(.hidden)
                .lineLimit(1)
                .truncationMode(.tail)
                .tooltip("Model · \(model.displayName)")
                .composerControlHitRegion()
            status
            reasoningMenu
            ConversationSpeedControl(model: model, speed: $speed, symbolHeight: symbolHeight)
                .tooltip(model.supportsUltrafast ? "Speed · Hold for Ultrafast" : "Fast mode")
                .composerControlHitRegion()
        }
        .frame(height: ControlMetrics.minimumTarget * scale)
    }

    private var reasoningMenu: some View {
        AppMenu {
            Picker("Reasoning Effort", selection: $reasoning.nativeSelectionFeedback()) {
                ForEach(ReasoningSelection.choices(among: availableEfforts)) { choice in
                    Text(choice.label).tag(choice)
                }
            }
            .pickerStyle(.inline)
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    gauge
                    Text(reasoning.label)
                    Image(systemName: "chevron.down")
                        .scaledFont(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .scaledFont(.subheadline.weight(.semibold))
                .padding(.horizontal, 6)
                gauge
            }
            .frame(minWidth: ControlMetrics.minimumTarget * scale, minHeight: ControlMetrics.minimumTarget * scale)
            .contentShape(.rect)
        }
        .menuIndicator(.hidden)
        .foregroundStyle(.primary)
        .disabled(availableEfforts.isEmpty)
        .tooltip("Reasoning effort · \(reasoning.label)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Reasoning effort")
        .accessibilityValue(reasoning.label)
        .accessibilityIdentifier("conversation-reasoning-control")
        .composerControlHitRegion()
    }

    private var gauge: some View {
        ReasoningEffortIndicator(position: ReasoningGaugePosition(efforts: availableEfforts, selection: reasoning),
                                 height: symbolHeight)
    }
}
#endif
