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
                    ChangeReviewHeader(model: model, review: nil, remoteHomePath: remoteHomePath)
                    ChangeReviewPlaceholder()
                }
            }
        case .ready(let review) where review.files.isEmpty && review.unlistedFiles == 0:
            ChangeReviewMessage(model: model, review: review, remoteHomePath: remoteHomePath) {
                VStack(spacing: 0) {
                    if model.reply != nil {
                        ContentUnavailableView("Reply Edits Unavailable", systemImage: "doc.badge.ellipsis",
                                               description: Text("This reply’s edit record couldn’t be found."))
                            .frame(maxHeight: .infinity)
                    } else {
                        ContentUnavailableView(model.view.emptyTitle, systemImage: "checkmark.circle",
                                               description: Text(model.view.emptyDescription))
                            .frame(maxHeight: .infinity)
                    }
                    ChangeReviewNotices(review: review, remoteHomePath: remoteHomePath)
                }
            }
        case .ready(let review):
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ChangeReviewHeader(model: model, review: review, remoteHomePath: remoteHomePath)
                        if model.reply != nil, review.roots.count > 1 {
                            AppMenu {
                                ForEach(review.roots, id: \.self) { root in
                                    Button(WorkingDirectoryPathFormatter.displayPath(root, remoteHomePath: remoteHomePath)) {
                                        if let file = review.files.first(where: { $0.root == root }) {
                                            reader.scrollTo(file.id, anchor: .top)
                                        }
                                    }
                                }
                            } label: {
                                Label("\(review.roots.count) checkouts", systemImage: "folder")
                                    .scaledFont(.subheadline)
                            }
                            .padding(.horizontal, 16)
                        }
                        ForEach(review.files) { file in
                            if case .conversation = review.scope, file.isFirstInRoot {
                                ChangeReviewRootHeader(root: file.root, remoteHomePath: remoteHomePath)
                            }
                            DiffFileSection(model: model, file: file) { edit in
                                guard let target = review.files.first(where: { $0.editID == edit }) else { return }
                                if model.isCollapsed(target) { model.toggleCollapsed(target) }
                                reader.scrollTo(target.id, anchor: .top)
                            }
                            .id(file.id)
                        }
                        ChangeReviewFooter(model: model, review: review, remoteHomePath: remoteHomePath)
                    }
                }
                .accessibilityIdentifier("change-review-files")
                .onAppear {
                    if let path = model.reply?.path, let target = review.files.last(where: { $0.originalPath == path }), target.id != review.files.first?.id {
                        reader.scrollTo(target.id, anchor: .top)
                    }
                }
            }
        case .unavailable(let reason):
            ChangeReviewMessage(model: model, review: nil, remoteHomePath: remoteHomePath) {
                ChangeReviewUnavailable(reason: reason, folder: WorkingDirectoryPathFormatter.displayPath(
                    model.root ?? model.directory, remoteHomePath: remoteHomePath))
            }
        case .noRecentEdits(let isComplete):
            ChangeReviewMessage(model: model, review: nil, remoteHomePath: remoteHomePath) {
                ContentUnavailableView("No Recent Edits", systemImage: "clock",
                                       description: isComplete ? nil : Text("Some history couldn’t be read, so edits may be missing."))
            }
        case .anchorMissing(let isComplete):
            ChangeReviewMessage(model: model, review: nil, remoteHomePath: remoteHomePath) {
                ContentUnavailableView {
                    Label("Start Point Not Found", systemImage: "flag.slash")
                } description: {
                    Text(isComplete ? "That turn is no longer in this conversation."
                                    : "That turn is further back than the history this can read.")
                } actions: {
                    Button("Show Branch Changes") { model.select(.standard) }
                        .appButtonFeedback()
                }
            }
        case .failed(let message):
            ChangeReviewMessage(model: model, review: nil, remoteHomePath: remoteHomePath) {
                ContentUnavailableView {
                    Label(model.reply == nil ? "Couldn’t Read Changes" : "Couldn’t load this reply’s edits", systemImage: "exclamationmark.triangle")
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
    let remoteHomePath: String?
    @ViewBuilder let message: Message

    var body: some View {
        let notes = model.notes(outside: review)
        if notes.isEmpty {
            VStack(spacing: 0) {
                ChangeReviewHeader(model: model, review: review, remoteHomePath: remoteHomePath)
                message.frame(maxHeight: .infinity)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ChangeReviewHeader(model: model, review: review, remoteHomePath: remoteHomePath)
                    message.padding(.vertical, 24)
                    ReviewNotesOutsideComparison(model: model, drafts: notes)
                }
            }
        }
    }
}

private struct ReviewNotesOutsideComparison: View {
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
                    Text(location(of: draft.anchor))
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

    private func location(of anchor: ReviewNote.Anchor) -> String {
        let position = anchor.editPosition.map { " · \($0)" } ?? ""
        return "\(model.title(of: anchor.comparison)) · \((anchor.root as NSString).lastPathComponent) · \(anchor.path):\(anchor.line)\(position)"
    }
}

private struct ChangeReviewRootHeader: View {
    let root: String
    let remoteHomePath: String?

    var body: some View {
        Label(WorkingDirectoryPathFormatter.displayPath(root, remoteHomePath: remoteHomePath), systemImage: "folder")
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
    let remoteHomePath: String?

    var body: some View {
        if let reply = model.reply {
            VStack(alignment: .leading, spacing: 6) {
                if reply.edits.title != "Reply edits" {
                    Text(reply.edits.title).scaledFont(.headline).lineLimit(2)
                }
                HStack {
                    if let date = reply.edits.date {
                        Text("Reply · \(date.formatted(date: .abbreviated, time: .shortened))")
                    } else { Text("Reply edits") }
                    Spacer()
                    if model.isRefreshing { ProgressView().controlSize(.small) }
                    else {
                        Button("Refresh", systemImage: "arrow.clockwise", action: model.refresh)
                            .labelStyle(.iconOnly).appButtonFeedback()
                    }
                }
                if let review {
                    if !review.files.isEmpty { ChangeReviewSummary(totals: review.totals) }
                    if model.refreshFailed {
                        Text("Couldn’t refresh · \(review.capturedAt.formatted(date: .abbreviated, time: .shortened))")
                    }
                    if !review.isComplete { Text("Some edits unavailable") }
                    if !review.files.isEmpty, let path = reply.path, !review.files.contains(where: { $0.originalPath == path }) {
                        Text("Diff unavailable · \((path as NSString).lastPathComponent)")
                    }
                    if case .conversation(_, let commands, _) = review.scope, commands > 0,
                       !review.isComplete || !review.files.contains(where: { $0.origin != nil }) {
                        CommandScopeNote(count: commands)
                    }
                }
            }
            .scaledFont(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        } else {
            HStack(spacing: 10) {
                AppMenu {
                    if model.conversation != nil {
                        Section("Conversation") {
                            Picker("Conversation", selection: $model.selectedView) {
                                if case .since = model.view {
                                    Label(model.title(of: model.view), systemImage: ChangesView.sinceSymbol).tag(model.view)
                                }
                                Label(ChangesView.lastTurn.title, systemImage: ChangesView.lastTurn.systemImage)
                                    .tag(ChangesView.lastTurn)
                            }
                            .pickerStyle(.inline)
                            .labelsHidden()
                            if model.offersConversationViews {
                                ChangesStartMenu(model: model)
                            }
                        }
                    }
                    Section("Git") {
                        Picker("Git", selection: $model.selectedView) {
                            ForEach(ChangeSource.allCases, id: \.self) { source in
                                Label(source.title, systemImage: source.systemImage).tag(ChangesView.git(source))
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    if case .git = model.view, let checkouts = model.summary?.summary {
                        CheckoutPicker(model: model, checkouts: checkouts, remoteHomePath: remoteHomePath)
                    }
                    if let review, !review.files.isEmpty {
                        Divider()
                        Button("Collapse All Files", systemImage: "rectangle.compress.vertical") {
                            model.setAllCollapsed(true, in: review)
                        }
                        Button("Expand All Files", systemImage: "rectangle.expand.vertical") {
                            model.setAllCollapsed(false, in: review)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(model.title(of: model.view)).fontWeight(.semibold)
                        if case .git = model.view {
                            if let root = model.root {
                                Text((root as NSString).lastPathComponent)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Image(systemName: "chevron.up.chevron.down")
                            .scaledFont(TypeMetrics.symbol(11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .scaledFont(.headline)
                    .foregroundStyle(.primary)
                }
                .accessibilityIdentifier("change-review-source")

                if let review, !review.files.isEmpty || review.unlistedFiles > 0 {
                    ChangeReviewSummary(totals: review.totals)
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
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }
}

private struct ChangesStartMenu: View {
    let model: ChangeReviewModel

    var body: some View {
        AppMenu(trigger: .submenu) {
            Button("Now", action: model.countFromNow)
            ForEach(model.startPoints.prompts) { prompt in
                Button {
                    model.select(.since(prompt.anchor))
                } label: {
                    Text(prompt.preview)
                    Text(ChangesView.formattedTime(prompt.date))
                }
            }
        } label: {
            Label("Start From", systemImage: ChangesView.sinceSymbol)
        }
    }
}

struct CheckoutPicker: View {
    @Bindable var model: ChangeReviewModel
    let checkouts: PreparedChangeSummary
    let remoteHomePath: String?

    var body: some View {
        if !checkouts.workedIn.isEmpty {
            Section("Worked In") {
                Picker("Worked In", selection: $model.selectedRoot) {
                    ForEach(checkouts.workedIn, id: \.root) { checkout in
                        Label {
                            Text(displayPath(checkout.root))
                            if let totals = checkout.totals {
                                if totals.files == 0 { Text("No changes") } else { FileCount(files: totals.files).text }
                            } else {
                                Text("Couldn’t read")
                            }
                        } icon: {
                            Image(systemName: symbol(for: checkout.evidence))
                        }
                        .tag(Optional(checkout.root))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }
        if !checkouts.inFolder.isEmpty {
            Picker(selection: $model.selectedRoot) {
                ForEach(checkouts.inFolder, id: \.self) { root in
                    Text(displayPath(root)).tag(Optional(root))
                }
            } label: {
                Label("In \((model.directory as NSString).lastPathComponent)", systemImage: "folder")
            }
            .pickerStyle(.menu)
        }
        if !checkouts.complete {
            Text("Some checkouts may be missing.")
        }
    }

    private func displayPath(_ root: String) -> String {
        WorkingDirectoryPathFormatter.displayPath(root, remoteHomePath: remoteHomePath)
    }

    private func symbol(for evidence: Set<ChangeSummary.Evidence>) -> String {
        if evidence.contains(.edited) { "pencil" } else if evidence.contains(.command) { "terminal" } else { "folder" }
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
            FileCount(files: totals.files)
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
    let remoteHomePath: String?

    var body: some View {
        let outside = model.notes(outside: review)
        VStack(alignment: .leading, spacing: 0) {
            if !outside.isEmpty {
                ReviewNotesOutsideComparison(model: model, drafts: outside)
            }
            ChangeReviewNotices(review: review, remoteHomePath: remoteHomePath)
        }
    }
}

private struct ChangeReviewNotices: View {
    let review: ChangeReview
    let remoteHomePath: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .conversation(let window, let commands, let omittedAgents) = review.scope {
                if case .turn(let turn) = window, !turn.latest {
                    Text("Later turns made no edits.")
                }
                if modelShowsCommandNote(window), commands > 0 {
                    Text(commands == 1 ? "1 command ran. Some changes may be missing."
                                       : "\(commands) commands ran. Some changes may be missing.")
                }
                if omittedAgents > 0 {
                    Text(omittedAgents == 1 ? "Edits by 1 agent aren’t included." : "Edits by \(omittedAgents) agents aren’t included.")
                }
            }
            if review.unlistedFiles > 0 {
                Text(unlistedNotice)
            } else if !review.isComplete {
                if case .conversation = review.scope {
                    Text("Some history couldn’t be read, so edits may be missing.")
                } else {
                    Text("This comparison is too large to read completely.")
                }
            }
            if let detail { Text(detail).foregroundStyle(.tertiary) }
        }
        .scaledFont(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    private func modelShowsCommandNote(_ window: TurnChanges.Window) -> Bool {
        if case .reply = window { return false }
        return true
    }

    private var unlistedNotice: String {
        switch (review.files.isEmpty, review.unlistedFiles) {
        case (true, 1): "1 file isn’t shown."
        case (true, let count): "\(count) files aren’t shown."
        case (false, 1): "1 more file isn’t shown."
        case (false, let count): "\(count) more files aren’t shown."
        }
    }

    private var detail: String? {
        let time = review.capturedAt.formatted(date: .omitted, time: .shortened)
        switch review.scope {
        case .git(let source, let root, let branch, let base):
            let root = WorkingDirectoryPathFormatter.displayPath(root, remoteHomePath: remoteHomePath)
            let branch = branch ?? "Detached HEAD"
            let against = source == .branch ? base.map { " against \($0)" } ?? "" : ""
            return "\(branch)\(against) · \(root) · \(time)"
        case .conversation(.reply, _, _): return nil
        case .conversation(.turn(let turn), _, _):
            let start = ChangesView.formattedTime(turn.startedAt)
            return turn.running ? "Turn started \(start), still running · \(time)" : "Turn started \(start) · \(time)"
        case .conversation(.since(let since), _, _):
            let turns = since.turns == 1 ? "1 turn" : "\(since.turns) turns"
            guard let at = since.at else { return "Counting after the running turn · \(time)" }
            let start = ChangesView.formattedTime(at)
            return since.anchor.boundary == .end ? "After the reply at \(start) · \(turns) · \(time)"
                                                 : "From the prompt at \(start) · \(turns) · \(time)"
        }
    }
}

private struct ChangeReviewUnavailable: View {
    let reason: ChangeUnavailability
    let folder: String

    var body: some View {
        switch reason {
        case .missingDirectory:
            ContentUnavailableView("Folder Not Found", systemImage: "folder.badge.questionmark",
                                   description: Text("\(folder) doesn’t exist on this host."))
        case .notRepository:
            ContentUnavailableView("Not a Git Repository", systemImage: "folder",
                                   description: Text("\(folder) isn’t inside a Git repository."))
        case .noBaseBranch:
            ContentUnavailableView("No Base Branch", systemImage: "arrow.triangle.branch",
                                   description: Text("There’s no main or master branch to compare with."))
        case .noMergeBase:
            ContentUnavailableView("No Shared History", systemImage: "arrow.triangle.branch",
                                   description: Text("This branch has no commit in common with its base."))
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

    var body: some View {
        text
    }

    var text: Text {
        Text(files == 1 ? "1 file" : "\(files) files")
    }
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

private struct ChangeReviewPlaceholder: View {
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

extension ChangesView {
    static let sinceSymbol = "flag"

    var title: String {
        label(since: nil) ?? ChangeSource.branch.title
    }

    var systemImage: String {
        switch self {
        case .lastTurn: "clock.arrow.circlepath"
        case .since: Self.sinceSymbol
        case .git(let source): source.systemImage
        }
    }

    var emptyTitle: String {
        switch self {
        case .lastTurn, .since: "No Net Changes"
        case .git(let source): source.emptyTitle
        }
    }

    var emptyDescription: String {
        switch self {
        case .lastTurn: "The last turn’s edits cancel each other out."
        case .since: "Nothing changed since this point, or the edits cancel each other out."
        case .git(let source): source.emptyDescription
        }
    }
}

extension ChangeSource {
    var emptyTitle: String {
        switch self {
        case .uncommitted, .staged, .unstaged: "No Changes"
        case .branch: "No Branch Changes"
        }
    }

    var emptyDescription: String {
        switch self {
        case .uncommitted: "The working tree matches the last commit."
        case .staged: "Nothing is staged."
        case .unstaged: "Everything is staged."
        case .branch: "This branch matches its base."
        }
    }

    var systemImage: String {
        switch self {
        case .uncommitted: "square.and.pencil"
        case .staged: "tray.full"
        case .unstaged: "tray"
        case .branch: "arrow.triangle.branch"
        }
    }
}
