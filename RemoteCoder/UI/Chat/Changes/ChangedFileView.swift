import SwiftUI

struct ChangedFileView: View {
    let model: ChangeReviewModel
    let footprint: ChangeFootprint
    let fileID: TurnEdits.File.ID
    let show: (TurnEdits.File.ID?) -> Void
    let canAddComments: Bool
    let onAddComments: (String) -> Bool
    let close: (() -> Void)?

    var body: some View {
        let footprint = loadedFootprint ?? footprint
        if let index = footprint.files.firstIndex(where: { $0.id == fileID }) {
            let file = footprint.files[index]
            let reviewed = reviewedFile(file)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ChangedFileContent(model: model, file: reviewed)
                    }
                    .padding(.bottom, 12)
                }
                .id(file.id)
                .accessibilityIdentifier("changed-file-diff")
                .safeAreaBar(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        ChangedFileHeader(file: file, close: close)
                        if footprint.fileCount > 1 {
                            ChangedFilePosition(footprint: footprint, file: file) { show(nil) }
                        }
                        Divider()
                    }
                }
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    ChangedFileBar(model: model, previous: index > 0 ? footprint.files[index - 1].id : nil,
                                   next: index + 1 < footprint.files.count ? footprint.files[index + 1].id : nil,
                                   firstChange: reviewed.flatMap(firstChange), canAddComments: canAddComments,
                                   show: show,
                                   comment: { row, anchor in
                                       model.comment(on: anchor)
                                       reader.scrollTo(row, anchor: .center)
                                   }, onAddComments: onAddComments)
                }
            }
        }
    }

    private var loadedFootprint: ChangeFootprint? {
        guard case .ready(let review) = model.state, let loaded = review.footprint,
              loaded.files.contains(where: { $0.id == fileID }) else { return nil }
        return loaded
    }

    private func reviewedFile(_ file: ChangeFootprint.File) -> ReviewedFile? {
        guard case .ready(let review) = model.state else { return nil }
        return review.files.first { $0.id == file.id }
    }

    private func firstChange(in file: ReviewedFile) -> (DiffRow.ID, ReviewNote.Anchor)? {
        for row in file.rows {
            if case .line(let kind) = row.kind, kind != .context, let anchor = file.anchor(for: row) { return (row.id, anchor) }
        }
        return nil
    }
}

private struct ChangedFileContent: View {
    let model: ChangeReviewModel
    let file: ReviewedFile?

    var body: some View {
        if let file {
            DiffFileRows(model: model, file: file)
        } else {
            switch model.state {
            case .loading:
                ChangeReviewPlaceholder()
            case .failed(let message):
                ContentUnavailableView {
                    Label("Couldn’t Read Changes", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again", action: model.refresh).appButtonFeedback()
                }
            default:
                ContentUnavailableView("Diff Unavailable", systemImage: "doc.badge.ellipsis")
            }
        }
    }
}

private struct ChangedFileHeader: View {
    let file: ChangeFootprint.File
    let close: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 10) {
            if let close {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .scaledFont(TypeMetrics.symbol(15, weight: .semibold))
                        .frame(width: ControlMetrics.minimumTarget, height: ControlMetrics.minimumTarget)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .appGlass(in: .circle, interactive: true)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("change-review-close")
            }
            HStack(spacing: 10) {
                ChangeKindBadge(kind: file.kind)
                VStack(alignment: .leading, spacing: 1) {
                    Text(file.name)
                        .scaledFont(.subheadline.weight(.semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .truncationMode(.middle)
                    if !file.directory.isEmpty {
                        Text(file.directory)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    if dynamicTypeSize.isAccessibilitySize { counts }
                }
                Spacer(minLength: 0)
                if !dynamicTypeSize.isAccessibilitySize { counts }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(file.accessibilitySummary)
            .accessibilityAddTraits(.isHeader)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder private var counts: some View {
        if let lines = file.lines {
            FileLineCounts(lines: lines)
                .scaledFont(.subheadline.weight(.semibold))
                .fixedSize()
        }
    }
}

private struct ChangedFilePosition: View {
    let footprint: ChangeFootprint
    let file: ChangeFootprint.File
    let showAll: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.interfaceScale) private var scale

    var body: some View {
        let rank = footprint.areas.firstIndex { $0.files.contains { $0.id == file.id } }
        let color = rank.map { FootprintColor(rank: $0, colorScheme: colorScheme).fill }
        let files = rank.map { footprint.areas[$0].files } ?? footprint.files
        let position = (files.firstIndex { $0.id == file.id } ?? 0) + 1
        let stacked = dynamicTypeSize.isAccessibilitySize || scale > 1
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 6))
        layout {
            HStack(spacing: 6) {
                if let color, let rank {
                    Circle().fill(color).frame(width: 7, height: 7)
                    Text(footprint.areas[rank].name)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if files.count > 1 {
                    Text("\(position) of \(files.count)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            if !stacked { Spacer(minLength: 0) }
            Button(action: showAll) {
                HStack(spacing: 5) {
                    Text("All \(footprint.fileCount)\(footprint.isComplete ? "" : "+")").foregroundStyle(.secondary)
                    if let lines = footprint.lines { DiffCounts(additions: lines.additions, deletions: lines.deletions, compact: scale > 1) }
                    Image(systemName: "chevron.right")
                        .scaledFont(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .fontWeight(.semibold)
                .padding(.vertical, 8)
                .contentShape(.rect)
            }
            .buttonStyle(ResponsiveButtonStyle(feedback: .disclosure))
            .fixedSize()
            .accessibilityLabel("Review all \(footprint.accessibilitySummary)")
            .accessibilityIdentifier("changed-file-review-all")
        }
        .scaledFont(.caption)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        .background((color ?? .clear).opacity(colorScheme == .dark ? 0.16 : 0.08))
    }
}

private struct ChangedFileBar: View {
    let model: ChangeReviewModel
    let previous: TurnEdits.File.ID?
    let next: TurnEdits.File.ID?
    let firstChange: (row: DiffRow.ID, anchor: ReviewNote.Anchor)?
    let canAddComments: Bool
    let show: (TurnEdits.File.ID?) -> Void
    let comment: (DiffRow.ID, ReviewNote.Anchor) -> Void
    let onAddComments: (String) -> Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let written = model.writtenNoteCount
        HStack(spacing: 6) {
            if previous != nil || next != nil {
                step("Previous File", symbol: "chevron.left", to: previous)
                step("Next File", symbol: "chevron.right", to: next)
                #if os(iOS)
                if let next, !dynamicTypeSize.isAccessibilitySize {
                    Button("Next file") { show(next) }
                        .buttonStyle(ResponsiveButtonStyle(feedback: .selection))
                        .foregroundStyle(.secondary)
                        .fontWeight(.medium)
                        .accessibilityHidden(true)
                }
                #endif
            }
            Spacer(minLength: 8)
            if written > 0 {
                Button(written == 1 ? "Add Comment" : "Add \(written) Comments", systemImage: "text.bubble.fill") {
                    guard let prompt = model.commentsPrompt(), onAddComments(prompt) else { return }
                    model.clearNotes()
                }
                .disabled(!canAddComments)
                .accessibilityHint("Adds to your message")
                .accessibilityIdentifier("change-review-add-comments")
            } else {
                Button("Comment", systemImage: "text.bubble") {
                    if let firstChange { comment(firstChange.row, firstChange.anchor) }
                }
                .disabled(firstChange == nil)
                .accessibilityIdentifier("changed-file-comment")
            }
        }
        #if os(iOS)
        .scaledFont(.subheadline.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        #else
        .buttonStyle(.bordered)
        #endif
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func step(_ title: LocalizedStringKey, symbol: String, to file: TurnEdits.File.ID?) -> some View {
        #if os(macOS)
        Button(title, systemImage: symbol) { show(file) }
            .labelStyle(.iconOnly)
            .help(title)
            .disabled(file == nil)
        #else
        Button { show(file) } label: {
            Image(systemName: symbol)
                .scaledFont(TypeMetrics.symbol(14, weight: .semibold))
                .foregroundStyle(file == nil ? .tertiary : .primary)
                .frame(width: ControlMetrics.minimumTarget, height: ControlMetrics.minimumTarget)
                .background(Color.appSubtleFill, in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(ResponsiveButtonStyle(feedback: .selection))
        .disabled(file == nil)
        .accessibilityLabel(title)
        #endif
    }
}
