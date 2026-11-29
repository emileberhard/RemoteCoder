import SwiftUI

extension EnvironmentValues {
    @Entry var visualScreen: ChatScreenModel?
}

@Observable @MainActor
final class VisualPageIssues {
    private(set) var messages: [String] = []
    var fixing = false

    func record(_ message: String, row: VisualRow) {
        guard !messages.contains(message), messages.count < VisualContext.maximumErrors else { return }
        messages.append(message)
        let first = String(message.prefix(while: { !$0.isNewline }))
        AppLogger(category: "Visual").notice("error title=\(row.title) version=\(row.version.reference.digest) message=\(first) askToFix=false")
    }
}

struct VisualTranscriptRow: View {
    let row: VisualRow

    var body: some View {
        switch row.placement {
        case .latest:
            HTMLVisualInline(url: row.version.reference.url, title: row.title, row: row)
                .id(row.version.reference.digest)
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
            screen?.openVisual(row, from: row.rowID)
        } label: {
            HStack {
                Text("\(row.title) · earlier version").lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .scaledFont(.caption)
        .foregroundStyle(.secondary)
        .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 1, pressedOpacity: 0.7))
        .chromeTransitionSource(row.rowID)
    }
}

struct VisualOpenRow: View {
    let row: VisualRow
    let screen: ChatScreenModel

    var body: some View {
        Button { screen.openVisual(row, from: row.rowID) } label: {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.on.rectangle").foregroundStyle(.tint)
                Text(row.title).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.left.and.arrow.down.right").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .transcriptContentCard()
            .contentShape(.rect(cornerRadius: TranscriptContentCard.cornerRadius))
        }
        .scaledFont(.subheadline)
        .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 0.98, pressedOpacity: 0.8))
        .accessibilityLabel("Open \(row.title)")
        .chromeTransitionSource(row.rowID)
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
                    Text(row.title).lineLimit(1)
                    Spacer()
                    Image(systemName: "arrow.up.left.and.arrow.down.right").accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ResponsiveButtonStyle(feedback: .buttonPress, pressedScale: 1, pressedOpacity: 0.7))
            .accessibilityLabel("Open \(row.title)")
            .chromeTransitionSource(row.rowID)
            if issues.fixing {
                ProgressView().controlSize(.small)
            } else if !issues.messages.isEmpty {
                Button("Ask to fix", systemImage: "exclamationmark.triangle") {
                    issues.fixing = true
                    Task {
                        defer { issues.fixing = false }
                        do {
                            guard let visual = screen.visualID(titled: row.title) else { return }
                            for message in issues.messages { screen.touches.recordError(message, on: visual, version: row.version) }
                            try await screen.sendFromVisual("Fix the error in “\(row.title)”.", visual: visual,
                                                            version: row.version, fixing: true)
                            AppLogger(category: "Visual").notice("askToFix title=\(row.title) version=\(row.version.reference.digest)")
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

struct VisualContextChip: View {
    let context: VisualContext
    @Environment(\.visualScreen) private var screen
    @InterfaceScaledMetric(relativeTo: .caption) private var height = ComposerMetrics.attachmentTileHeight

    var body: some View {
        Button { screen?.openVisual(context) } label: {
            AttachmentTileSummary(symbol: "rectangle.on.rectangle", title: context.title,
                                  maximumWidth: height * 6.5, truncation: .tail) {
                if !context.pins.isEmpty {
                    Text("\(context.pins.count) \(context.pins.count == 1 ? "pin" : "pins")")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minWidth: height * 2.6, maxWidth: height * 6.5)
            .frame(height: height)
            .background(.background.secondary, in: .rect(cornerRadius: 12))
            .contentShape(.rect)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .selection, pressedScale: 0.97, pressedOpacity: 0.8))
        .accessibilityLabel("Open \(context.title)")
    }
}
