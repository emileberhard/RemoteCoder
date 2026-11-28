import SwiftUI

extension EnvironmentValues {
    @Entry var visualScreen: ChatScreenModel?
    @Entry var visualZoomNamespace: Namespace.ID?
}

extension View {
    func visualZoomSource(_ id: String?) -> some View { modifier(VisualZoomSource(id: id)) }
}

private struct VisualZoomSource: ViewModifier {
    let id: String?
    @Environment(\.visualZoomNamespace) private var namespace

    func body(content: Content) -> some View {
        #if os(iOS)
        if let id, let namespace { content.matchedTransitionSource(id: id, in: namespace) }
        else { content }
        #else
        content
        #endif
    }
}

@Observable @MainActor
final class VisualPageIssues {
    private(set) var messages: [String] = []
    var fixing = false

    func record(_ message: String, row: VisualRow) {
        guard !messages.contains(message), messages.count < VisualContext.maximumErrors else { return }
        messages.append(message)
        let first = String(message.prefix(while: { !$0.isNewline }))
        AppLogger(category: "Visual").notice("error title=\(row.visual.title) version=\(row.version.reference.digest) message=\(first) askToFix=false")
    }
}

struct VisualTranscriptRow: View {
    let row: VisualRow

    var body: some View {
        switch row.placement {
        case .latest:
            HTMLVisualInline(url: row.version.reference.url, title: row.visual.title, row: row)
        case .earlier:
            EarlierVersionRow(row: row)
        }
    }
}

struct EarlierVersionRow: View {
    let row: VisualRow
    @Environment(\.visualScreen) private var screen

    var body: some View {
        Button {
            guard screen?.openAddress == row.visual.conversation else { return }
            screen?.viewer.open(row)
        } label: {
            HStack {
                Text("\(row.visual.title) · earlier version").lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .scaledFont(.caption)
        .foregroundStyle(.secondary)
        .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 1, pressedOpacity: 0.7))
        .visualZoomSource(row.rowID)
    }
}

struct VisualCaption: View {
    let row: VisualRow
    let issues: VisualPageIssues
    let screen: ChatScreenModel
    let open: @MainActor () async -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button { Task { await open() } } label: {
                HStack {
                    Text(row.visual.title).lineLimit(1)
                    Spacer()
                    Image(systemName: "arrow.up.left.and.arrow.down.right").accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 1, pressedOpacity: 0.7))
            .accessibilityLabel("Open \(row.visual.title)")
            if issues.fixing {
                ProgressView().controlSize(.small)
            } else if !issues.messages.isEmpty {
                Button("Ask to fix", systemImage: "exclamationmark.triangle") {
                    issues.fixing = true
                    Task {
                        defer { issues.fixing = false }
                        do {
                            try await screen.sendFromVisual("Fix the error in “\(row.visual.title)”.", visual: row.visual,
                                                            version: row.version, fixing: true)
                            AppLogger(category: "Visual").notice("askToFix title=\(row.visual.title) version=\(row.version.reference.digest)")
                        } catch {
                            screen.present(.conversation(error.localizedDescription))
                        }
                    }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 1, pressedOpacity: 0.7))
            }
        }
        .scaledFont(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, 6)
    }
}
