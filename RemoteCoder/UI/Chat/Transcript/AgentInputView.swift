import SwiftUI

struct AgentInputView: View {
    let row: AgentInputRow
    @Environment(\.agentConversationOpener) private var opener
    @Environment(\.transcriptRowPresentation) private var presentation
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var localExpanded = false
    @State private var showsOriginal = false

    var body: some View {
        let expanded = presentation?.timelineExpanded ?? localExpanded
        let sender = opener?.resolve(row.input.sender)
        let callback = sender?.hostID == opener?.hostID && sender?.threadID == row.threadID
        let name = callback ? "Callback" : sender.flatMap { opener?.title($0) } ?? "Agent"
        let label = row.input.status ?? name
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if let presentation { presentation.timelineExpanded = !expanded }
                else { localExpanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: callback ? "arrow.uturn.backward" : "arrow.down.left")
                    Text(verbatim: label).fontWeight(.semibold)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    if !expanded {
                        Text(verbatim: row.preview)
                            .foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .scaledFont(.caption2)
                }
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: [name, row.input.status, row.preview].compactMap { $0 }.joined(separator: ", ")))
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                if let reason = row.input.reason { Text(verbatim: reason) }
                if let effects = row.input.effects {
                    Text(effects == "mayHaveRun" ? "Work may have run" : "Work did not start")
                }
                if row.input.result?.state == .unavailable { Text("Result unavailable") }
                Text(verbatim: row.input.text).textSelection(.enabled)
                if row.input.result?.truncated == true { Text("Preview truncated").foregroundStyle(.secondary) }
                HStack {
                    if !callback, let sender {
                        Button { opener?.open(sender) } label: {
                            Label(name, systemImage: "arrow.up.forward").lineLimit(1)
                        }
                    }
                    Spacer()
                    Button("Copy") { HapticService.shared.copy(row.input.text) }
                }
                if row.original != row.input.text {
                    DisclosureGroup("Original input", isExpanded: $showsOriginal) {
                        Text(verbatim: row.original).textSelection(.enabled).scaledFont(.caption)
                    }
                }
            }
        }
        .scaledFont(.footnote)
        .padding(.horizontal, 12)
        .padding(.bottom, expanded ? 12 : 0)
        .background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
        .padding(.leading, 24)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
