import SwiftUI

struct ChangeReviewView: View {
    let model: ChangeReviewModel
    let remoteHomePath: String?
    let canAddComments: Bool
    let onAddComments: (String) -> Bool

    var body: some View {
        ChangeReviewContent(model: model, remoteHomePath: remoteHomePath)
            .safeAreaBar(edge: .bottom, spacing: 0) {
                ChangeReviewCommentBar(model: model, canAddComments: canAddComments, onAddComments: onAddComments)
            }
    }
}

private struct ChangeReviewContent: View {
    let model: ChangeReviewModel
    let remoteHomePath: String?

    var body: some View {
        switch model.state {
        case .loading:
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ChangeReviewHeader(model: model, review: nil)
                    ChangeReviewPlaceholder()
                }
            }
        case .ready(let review) where review.isEmpty:
            ChangeReviewMessage(model: model, review: review) {
                if !review.isComplete {
                    ContentUnavailableView("Changes Not Counted", systemImage: "questionmark.circle",
                                           description: Text("Some files changed but couldn’t be counted."))
                } else if model.scope == .chat {
                    ContentUnavailableView("No Changes", systemImage: "checkmark.circle",
                                           description: Text("This chat hasn’t changed any files."))
                } else {
                    ContentUnavailableView("No Net Changes", systemImage: "checkmark.circle",
                                           description: Text("This turn’s edits cancel each other out."))
                }
            }
        case .ready(let review):
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ChangeReviewHeader(model: model, review: review)
                        ForEach(review.files) { file in
                            if file.isFirstInCheckout {
                                ChangeReviewCheckoutHeader(checkout: file.id.checkout, remoteHomePath: remoteHomePath)
                            }
                            DiffFileSection(model: model, file: file).id(file.id)
                        }
                        ChangeReviewFooter(model: model, review: review)
                    }
                }
                .accessibilityIdentifier("change-review-files")
                .onAppear {
                    if let file = model.openedFile, file != review.files.first?.id { reader.scrollTo(file, anchor: .top) }
                }
            }
        case .failed(let message):
            ChangeReviewMessage(model: model, review: nil) {
                ContentUnavailableView {
                    Label("Couldn’t Read Changes", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again", action: model.refresh)
                        .appButtonFeedback()
                }
            }
        }
    }
}

private struct ChangeReviewMessage<Message: View>: View {
    let model: ChangeReviewModel
    let review: ChangeReview?
    @ViewBuilder let message: Message

    var body: some View {
        let notes = model.notes(outside: review)
        if notes.isEmpty {
            VStack(spacing: 0) {
                ChangeReviewHeader(model: model, review: review)
                message.frame(maxHeight: .infinity)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ChangeReviewHeader(model: model, review: review)
                    message.padding(.vertical, 24)
                    ReviewNotesOutsideReview(model: model, drafts: notes)
                }
            }
        }
    }
}

private struct ReviewNotesOutsideReview: View {
    let model: ChangeReviewModel
    let drafts: [ReviewNoteDraft]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Comments on Lines Not Shown")
                .scaledFont(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .padding(.top, 16)
            ForEach(drafts) { draft in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\((draft.anchor.file.checkout as NSString).lastPathComponent) · \(draft.anchor.file.path):\(draft.anchor.line)")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                    Text(draft.anchor.excerpt.trimmingCharacters(in: .whitespaces))
                        .scaledFont(TypeMetrics.code)
                        .lineLimit(2)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                ReviewNoteEditor(model: model, draft: draft)
            }
        }
    }
}

private struct ChangeReviewCheckoutHeader: View {
    let checkout: String
    let remoteHomePath: String?

    var body: some View {
        Label(WorkingDirectoryPathFormatter.displayPath(checkout, remoteHomePath: remoteHomePath), systemImage: "folder")
            .scaledFont(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.head)
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 6)
    }
}

private struct ChangeReviewHeader: View {
    @Bindable var model: ChangeReviewModel
    let review: ChangeReview?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let turnID = model.turnID {
                Picker("Changes from", selection: $model.selectedScope) {
                    Text("This Turn").tag(ChangeReviewModel.Scope.turn(turnID))
                    Text("Whole Chat").tag(ChangeReviewModel.Scope.chat)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("change-review-scope")
            }
            HStack(spacing: 10) {
                if let review, !review.isEmpty { ChangeReviewSummary(totals: review.totals) }
                if model.refreshFailed, let review {
                    Text("Couldn’t refresh · \(review.capturedAt.formatted(date: .omitted, time: .shortened))")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if model.isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Refresh", systemImage: "arrow.clockwise", action: model.refresh)
                        .labelStyle(.iconOnly)
                        .appButtonFeedback()
                        .tooltip("Read the changes again")
                        .accessibilityIdentifier("change-review-refresh")
                }
            }
            .frame(minHeight: 24)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

private struct ChangeReviewSummary: View {
    let totals: ChangeTotals

    var body: some View {
        ViewThatFits(in: .horizontal) {
            counts(compact: false)
            counts(compact: true)
        }
        .scaledFont(.subheadline.monospacedDigit())
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private func counts(compact: Bool) -> some View {
        HStack(spacing: 6) {
            FileCount(files: totals.files, isComplete: totals.isComplete)
                .foregroundStyle(.secondary)
            if let lines = totals.lines {
                DiffCounts(additions: lines.additions, deletions: lines.deletions, compact: compact)
            }
        }
    }
}

private struct ChangeReviewFooter: View {
    let model: ChangeReviewModel
    let review: ChangeReview

    var body: some View {
        let outside = model.notes(outside: review)
        VStack(alignment: .leading, spacing: 0) {
            if !outside.isEmpty {
                ReviewNotesOutsideReview(model: model, drafts: outside)
            }
            if let notice {
                Text(notice)
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        }
    }

    private var notice: String? {
        switch review.unlistedFiles {
        case 0: nil
        case 1: "1 more file isn’t shown."
        case let count: "\(count) more files aren’t shown."
        }
    }
}

private struct ChangeReviewCommentBar: View {
    let model: ChangeReviewModel
    let canAddComments: Bool
    let onAddComments: (String) -> Bool

    var body: some View {
        let count = model.writtenNoteCount
        Group {
            if count > 0 {
                HStack(spacing: 12) {
                    Button("Discard", systemImage: "trash", role: .destructive, action: model.clearNotes)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .tooltip("Discard the comments")
                    Button {
                        guard let prompt = model.commentsPrompt(), onAddComments(prompt) else { return }
                        model.clearNotes()
                    } label: {
                        Label(count == 1 ? "Add Comment to Message" : "Add \(count) Comments to Message", systemImage: "text.bubble")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!canAddComments)
                    .accessibilityIdentifier("change-review-add-comments")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.25), value: count > 0)
    }
}

struct FileCount: View {
    let files: Int
    var isComplete = true

    var body: some View {
        Text(isComplete ? exact : "\(files)+ files").accessibilityLabel(spoken)
    }

    var spoken: String { isComplete ? exact : "At least \(exact)" }

    private var exact: String { files == 1 ? "1 file" : "\(files) files" }
}

struct DiffCounts: View {
    let additions: Int
    let deletions: Int
    var compact = false

    var body: some View {
        HStack(spacing: 4) {
            Text("+\(count(additions))").foregroundStyle(DiffPalette.added)
            Text("−\(count(deletions))").foregroundStyle(DiffPalette.removed)
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(additions) added, \(deletions) removed")
    }

    private func count(_ lines: Int) -> String {
        compact ? lines.formatted(.number.notation(.compactName)) : String(lines)
    }
}

struct ChangeReviewPlaceholder: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(0..<4, id: \.self) { file in
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 4).frame(width: 180, height: 14)
                    ForEach(0..<(file.isMultiple(of: 2) ? 5 : 3), id: \.self) { line in
                        RoundedRectangle(cornerRadius: 3).frame(width: CGFloat(120 + (line * 47) % 160), height: 10)
                    }
                }
            }
        }
        .foregroundStyle(.quaternary)
        .shimmer(isActive: true)
        .padding(16)
        .accessibilityLabel("Loading changes")
    }
}
