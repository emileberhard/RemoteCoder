import SwiftUI

struct AgentInputView: View {
    let row: AgentInputRow
    @Environment(\.agentConversationOpener) private var opener

    var body: some View {
        let sender = opener?.resolve(row.input.sender)
        let callback = sender?.hostID == opener?.hostID && sender?.threadID == row.threadID
        let name = callback ? "Callback" : sender.flatMap { opener?.title($0) } ?? "Agent"
        InputDisclosure(icon: callback ? "arrow.uturn.backward" : "arrow.down.left",
                        label: name, status: row.input.status, preview: row.preview,
                        original: row.original == row.input.text ? nil : row.original) {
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
        }
    }
}

struct InputDocumentView: View {
    let document: ProjectedInput.Document
    let original: String

    var body: some View {
        switch document {
        case .automation(let runs):
            if let first = runs.first {
                let name = runs.count == 1 ? first.name : String(localized: "\(runs.count) runs")
                InputDisclosure(icon: "clock.arrow.circlepath", label: name, status: nil, preview: first.summary, original: original) {
                    ForEach(runs.enumerated(), id: \.offset) { _, run in
                        VStack(alignment: .leading, spacing: 6) {
                            if runs.count > 1 { Text(verbatim: run.name).bold() }
                            Text(verbatim: run.summary)
                            DisclosureGroup("Task") { Text(verbatim: run.task).textSelection(.enabled) }
                            DisclosureGroup("Event") { Text(verbatim: run.event).textSelection(.enabled) }
                        }
                    }
                }
            }
        case .xml(let root, let preview, let fields):
            InputDisclosure(icon: "chevron.left.forwardslash.chevron.right", label: "XML · \(root)", status: nil,
                            preview: preview, original: original) {
                ForEach(fields.enumerated(), id: \.offset) { _, field in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: field.label).foregroundStyle(.secondary)
                        Text(verbatim: field.text).textSelection(.enabled)
                    }
                }
            }
        }
    }
}

private struct InputDisclosure<Content: View>: View {
    let icon: String
    let label: String
    let status: String?
    let preview: String
    let original: String?
    @ViewBuilder let content: () -> Content
    @Environment(\.transcriptRowPresentation) private var presentation
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var localExpanded = false
    @State private var showsOriginal = false

    var body: some View {
        let expanded = presentation?.timelineExpanded ?? localExpanded
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if let presentation { presentation.timelineExpanded = !expanded }
                else { localExpanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: icon)
                    Text(verbatim: status ?? label).fontWeight(.semibold)
                        .lineLimit(typeSize.isAccessibilitySize || expanded ? nil : 1)
                    if !expanded {
                        Text(verbatim: preview)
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
            .accessibilityLabel(Text(verbatim: [label, status, preview].compactMap { $0 }.joined(separator: ", ")))
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                content()
                if let original {
                    DisclosureGroup("Original input", isExpanded: $showsOriginal) {
                        Text(verbatim: original).textSelection(.enabled).scaledFont(.caption)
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
