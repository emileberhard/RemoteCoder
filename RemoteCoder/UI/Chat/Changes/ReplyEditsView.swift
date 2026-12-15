import SwiftUI

extension EnvironmentValues {
    @Entry var reviewPresentation: ReviewPresentation?
}

struct ReplyEditsView: View {
    let edits: ReplyEdits
    @Environment(\.reviewPresentation) private var reviews
    @Environment(\.visualScreen) private var screen
    @Environment(\.transcriptRowPresentation) private var presentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var localExpanded = false
    @State private var localPath: String?

    private var expanded: Bool {
        get { presentation?.timelineExpanded ?? localExpanded }
        nonmutating set {
            if let presentation { presentation.timelineExpanded = newValue } else { localExpanded = newValue }
        }
    }

    private var path: String? {
        get { presentation?.previewPath ?? localPath }
        nonmutating set {
            if let presentation { presentation.previewPath = newValue } else { localPath = newValue }
        }
    }

    private var summary: String {
        if edits.interrupted { return "Edits before interruption" }
        if edits.totals.files == 1, let file = edits.files.first {
            if edits.committedOnly { return "\(file.label) · Committed" }
            return edits.observedCount == 0 ? file.label : "\(file.label) · Changed during reply"
        }
        if edits.committedOnly { return "\(edits.totals.files) files committed" }
        if edits.observedCount == edits.totals.files { return "\(edits.totals.files) files changed during reply" }
        if edits.observedCount > 0 { return "\(edits.totals.files - edits.observedCount) edited · \(edits.observedCount) observed" }
        return "\(edits.totals.files) files edited"
    }

    private var drafts: Int {
        guard let model = reviews?.model, let screen,
              model.reviews(conversation: edits.threadID, directory: screen.workingDirectory, through: screen.target.gatewayClient)
        else { return 0 }
        return model.draftCount(for: edits.turnID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 6) {
                    Text(summary).lineLimit(2).truncationMode(.middle)
                    if let counts = edits.totals.lines {
                        DiffCounts(additions: counts.additions, deletions: counts.deletions)
                    } else if edits.totals.files == 1, let file = edits.files.first, file.edits > 1 {
                        Text("\(file.edits) edits").scaledFont(.caption)
                    }
                    DisclosureChevron(isExpanded: expanded)
                    if drafts > 0 {
                        Spacer(minLength: 0)
                        Label(drafts == 1 ? "1 draft" : "\(drafts) drafts", systemImage: "text.bubble")
                            .scaledFont(.caption).foregroundStyle(.tint)
                    }
                }
                .scaledFont(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(ResponsiveButtonStyle(feedback: .disclosure, pressedScale: 0.99))
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("reply-edits-\(edits.turnID)")
            if edits.missing > 0 && (!expanded || edits.missing > edits.files.count(where: { $0.preview.isMissing })) {
                Text(edits.missing == 1 ? "1 diff unavailable" : "\(edits.missing) diffs unavailable")
                    .scaledFont(.caption).foregroundStyle(.secondary)
            }
            if expanded { detail }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: expanded)
        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: path)
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(edits.files) { file in
                if edits.totals.files == 1 {
                    if summary != file.label {
                        Text(file.label).scaledFont(.subheadline).padding(10)
                    }
                    FileEditPreview(file: file)
                } else {
                    Button { path = path == file.path ? nil : file.path } label: {
                        HStack(spacing: 6) {
                            Text(file.label).lineLimit(2).truncationMode(.middle)
                            Spacer(minLength: 4)
                            if file.preview.isMissing {
                                Text("Diff unavailable").foregroundStyle(.orange).scaledFont(.caption)
                            } else if file.edits > 1 {
                                Text("\(file.edits) edits").foregroundStyle(.secondary)
                            } else if let counts = file.preview.counts {
                                DiffCounts(additions: counts.additions, deletions: counts.deletions)
                            }
                            DisclosureChevron(isExpanded: path == file.path)
                        }
                        .scaledFont(.subheadline)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(ResponsiveButtonStyle(feedback: .disclosure, pressedScale: 0.99))
                    .accessibilityValue(path == file.path ? "Expanded" : "Collapsed")
                    if path == file.path { FileEditPreview(file: file) }
                    Divider()
                }
            }
            let more = edits.totals.files - edits.files.count
            if more > 0 { note(more == 1 ? "And 1 more file" : "And \(more) more files") }
            if edits.incomplete { note("Some edits may be missing.") }
            else if edits.commands > 0 && !edits.hasShellRecord {
                CommandScopeNote(count: edits.commands).padding(.horizontal, 12).padding(.vertical, 6)
            }
            Divider()
            Button {
                guard let screen, let reviews else { return }
                reviews.request = ReplyReview(edits: edits, path: edits.totals.files == 1 ? edits.files.first?.path : path, screen: screen)
            } label: {
                HStack {
                    Text(edits.totals.files == 1 || edits.incomplete ? "Review changes" : "Review all \(edits.totals.files) files")
                    Spacer()
                    Image(systemName: "arrow.up.left.and.arrow.down.right").foregroundStyle(.secondary)
                }
                .scaledFont(.subheadline.weight(.medium))
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .appButtonFeedback()
            .accessibilityIdentifier("reply-edits-review")
        }
        .background(.fill.quaternary)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
    }

    private func note(_ text: String) -> some View {
        Text(text).scaledFont(.caption).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 6)
    }
}

struct CommandScopeNote: View {
    let count: Int

    var body: some View {
        Text(count == 1 ? "1 command ran. Some changes may be missing." : "\(count) commands ran. Some changes may be missing.")
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
    }
}

private struct FileEditPreview: View {
    let file: ReplyEdits.File
    @State private var highlighted: (file: ReplyEdits.File, rows: [DiffRow])?

    var body: some View {
        let preview = file.preview
        VStack(alignment: .leading, spacing: 0) {
            if let label = editOriginLabel(file.origin) { note(label) }
            if file.edits > 1 { note("Edit \(file.edits) of \(file.edits)") }
            if preview.isMissing { note("Diff unavailable") }
            else if preview.lines.isEmpty && !preview.clipped { note("No lines to preview") }
            else {
                let rows = displayedRows
                let digits = String(rows.compactMap { $0.newNumber ?? $0.oldNumber }.max() ?? 0).count
                ForEach(rows) { row in
                    if case .line(let kind) = row.kind {
                        DiffLineView(row: row, kind: kind, gutterDigits: digits).lineLimit(3)
                    }
                }
            }
            if preview.clipped { note(preview.lines.isEmpty ? "Open review for the full edit" : "Excerpt · Open review for the full edit") }
            else if let counts = preview.counts {
                let left = counts.additions + counts.deletions - preview.lines.count
                if left > 0 { note(left == 1 ? "1 more line" : "\(left) more lines") }
            }
        }
        .task(id: file) {
            let prepared = await ChangeReviewPreparation.preview(preview.lines, path: file.path)
            if !Task.isCancelled { highlighted = (file, prepared) }
        }
    }

    private var displayedRows: [DiffRow] {
        if let highlighted, highlighted.file == file { return highlighted.rows }
        return ChangeReviewPreparation.plainPreview(file.preview.lines)
    }

    private func note(_ text: String) -> some View {
        Text(text).scaledFont(.caption).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 6)
    }
}
