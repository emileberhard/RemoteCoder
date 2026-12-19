#if DEBUG
import SwiftUI

private enum ReplyEditsMock {
    static let large: ReplyEdits? = {
        let edit = PreviewFixtures.edit
        let first = [[
            edit("RemoteCoder/UI/Accounts/AccountUsagePresentation.swift", """
            @@ -38,7 +38,7 @@ struct AccountUsagePresentation {
                 var body: some View {
                     VStack(alignment: .leading, spacing: 6) {
            -            Text(title).font(.caption)
            +            Text(title).scaledFont(.caption)
                         UsageBar(value: usage.fraction)
                     }

            """, .update(movePath: nil)),
            edit("RemoteCoder/UI/Accounts/CodexUsageLimitRow.swift", "@@ -12,0 +13,1 @@\n+            .monospacedDigit()\n", .update(movePath: nil)),
            edit("RemoteCoder/UI/Accounts/ClaudeAccountViews.swift", "@@ -88 +88 @@\n-    UsageRing(value: usage)\n+    UsagePopoverButton(usage: usage)\n", .update(movePath: nil)),
        ]]
        let more = (1...19).map { index in
            edit("web-client/src/ui/accounts/usage-\(index).tsx", "@@ -\(index) +\(index) @@\n-old \(index)\n+new \(index)\n", .update(movePath: nil))
        }
        let again = [edit("RemoteCoder/UI/Accounts/ClaudeAccountViews.swift", "@@ -90 +90 @@\n-    .padding(8)\n+    .padding(10)\n", .update(movePath: nil))]
        return PreviewFixtures.replyEdits(first + [more, again], incomplete: true)
    }()

    static var pills: ChatScreenPreviewPills {
        ChatScreenPreviewPills(changes: large.map { ChangesPillContent(view: .lastTurn, count: .known($0.totals)) },
                               agents: PreviewFixtures.roster(count: 1, working: false))
    }

    static var smallPills: ChatScreenPreviewPills {
        ChatScreenPreviewPills(changes: PreviewFixtures.retryEdits.map { ChangesPillContent(view: .lastTurn, count: .known($0.totals)) },
                               agents: PreviewFixtures.roster(count: 1, working: false))
    }

    static func relative(_ path: String) -> String {
        let root = PreviewFixtures.workingDirectory + "/"
        return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : path
    }

    static func directory(_ path: String) -> String {
        (relative(path) as NSString).deletingLastPathComponent
    }

    static func name(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    static func symbol(_ path: String) -> String {
        path.hasSuffix(".swift") ? "swift" : "chevron.left.forwardslash.chevron.right"
    }

    static func filesLabel(_ count: Int) -> String {
        count == 1 ? "1 file" : "\(count) files"
    }
}

private struct ReplyEditsScene<Edits: View>: View {
    var endsSmall = false
    @ViewBuilder let edits: (ReplyEdits) -> Edits

    var body: some View {
        if endsSmall {
            large
            small
        } else {
            small
            large
        }
    }

    @ViewBuilder private var small: some View {
        PreviewMessage(user: "Uploads give up after one failure on a flaky network. Can they back off and retry?")
        PreviewThought(seconds: 41)
        PreviewMessage(reply: "Uploads now retry three times with a growing delay, and the new test covers a third consecutive failure.") {
            if let small = PreviewFixtures.retryEdits { edits(small) }
        }
    }

    @ViewBuilder private var large: some View {
        PreviewMessage(user: "Share the usage popover between iPhone, Mac and web, then ship it.")
        PreviewThought(seconds: 69)
        PreviewMessage(reply: """
        The shared popover is implemented on all three clients. Browser checks passed at every width, and the \
        live web preflight passed against each gateway.

        Native tests are still running. I'll release once they pass.
        """) {
            if let large = ReplyEditsMock.large { edits(large) }
        }
    }
}

private struct TodayExpanded: View {
    let edits: ReplyEdits
    private let presentation: TranscriptRowPresentation

    init(edits: ReplyEdits) {
        self.edits = edits
        presentation = TranscriptRowPresentation(store: TranscriptRowPresentations(), rowID: edits.turnID)
        presentation.timelineExpanded = true
    }

    var body: some View {
        ReplyEditsView(edits: edits).environment(\.transcriptRowPresentation, presentation)
    }
}

private struct ChatGPTCard: View {
    let edits: ReplyEdits
    var peeks = false

    private var title: String { edits.totals.files == 1 ? "1 file changed" : "\(edits.totals.files) files changed" }
    private var peekPath: String? { peeks ? edits.files.first?.path : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(title).scaledFont(.subheadline.weight(.semibold))
                if let lines = edits.totals.lines {
                    DiffCounts(additions: lines.additions, deletions: lines.deletions).scaledFont(.subheadline)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.up")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            Divider()
            ForEach(edits.files) { file in
                row(file)
                if peekPath == file.path { DiffPeek(file: file) }
                Divider().padding(.leading, 14)
            }
            footer
        }
        .clipShape(.rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.separator, lineWidth: 1)
        }
        .padding(.top, 10)
    }

    private func row(_ file: ReplyEdits.File) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(ReplyEditsMock.name(file.path))
                    .scaledFont(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(ReplyEditsMock.directory(file.path))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 4)
            FileCounts(file: file)
            if peeks {
                DisclosureChevron(isExpanded: peekPath == file.path).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
    }

    private var footer: some View {
        let more = edits.totals.files - edits.files.count
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(more > 0 ? (more == 1 ? "View 1 more file" : "View \(more) more files") : "Review changes")
                    .scaledFont(.subheadline.weight(.medium))
                Spacer()
                Image(systemName: "chevron.right").scaledFont(.caption.weight(.semibold))
            }
            .foregroundStyle(.tint)
            if edits.incomplete {
                Text("Some edits may be missing.").scaledFont(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
    }
}

private struct FileCounts: View {
    let file: ReplyEdits.File

    var body: some View {
        if file.edits > 1 {
            Text("\(file.edits) edits").scaledFont(.caption).foregroundStyle(.secondary)
        } else if let counts = file.preview.counts {
            DiffCounts(additions: counts.additions, deletions: counts.deletions).scaledFont(.footnote)
        }
    }
}

private struct DiffPeek: View {
    let file: ReplyEdits.File
    var limit = 6

    var body: some View {
        let rows = Array(ChangeReviewPreparation.plainPreview(file.preview.lines).prefix(limit))
        let digits = String(rows.compactMap { $0.newNumber ?? $0.oldNumber }.max() ?? 0).count
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                if case .line(let kind) = row.kind {
                    DiffLineView(row: row, kind: kind, gutterDigits: digits).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
        .background(.fill.quinary)
    }
}

private struct DiffStatBar: View {
    let lines: ChangeTotals.Lines

    var body: some View {
        let total = max(lines.additions + lines.deletions, 1)
        let added = Int((Double(lines.additions) / Double(total) * 5).rounded())
        let removed = min(5 - added, Int((Double(lines.deletions) / Double(total) * 5).rounded(.up)))
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(index < added ? AnyShapeStyle(DiffPalette.added)
                          : index < added + removed ? AnyShapeStyle(DiffPalette.removed) : AnyShapeStyle(.quaternary))
                    .frame(width: 7, height: 7)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ChangeCard: View {
    let edits: ReplyEdits

    private struct Group: Identifiable {
        let directory: String
        let count: Int
        var id: String { directory }
    }

    private var groups: [Group] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for path in edits.paths {
            let directory = ReplyEditsMock.directory(path)
            if counts[directory] == nil { order.append(directory) }
            counts[directory, default: 0] += 1
        }
        return order.map { Group(directory: $0, count: counts[$0] ?? 0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().padding(.leading, 14)
            if edits.paths.count <= 3 {
                ForEach(Array(edits.files.enumerated()), id: \.element.id) { index, file in
                    if index > 0 { Divider().padding(.leading, 44) }
                    fileRow(file)
                }
            } else {
                ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                    if index > 0 { Divider().padding(.leading, 44) }
                    groupRow(group)
                }
            }
            if edits.incomplete {
                Label("Some edits may be missing", systemImage: "exclamationmark.circle")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.top, 2)
                    .padding(.bottom, 10)
            }
        }
        .appContentSurface(.standard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.top, 10)
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(edits.totals.files == 1 ? "1 file changed" : "\(edits.totals.files) files changed")
                    .scaledFont(.subheadline.weight(.semibold))
                if let lines = edits.totals.lines {
                    HStack(spacing: 6) {
                        DiffCounts(additions: lines.additions, deletions: lines.deletions).scaledFont(.caption.weight(.medium))
                        DiffStatBar(lines: lines)
                    }
                } else {
                    Text(groups.count == 1 ? "in 1 folder" : "across \(groups.count) folders")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Text("Review")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.tint)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(.tint.opacity(0.14), in: .capsule)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func fileRow(_ file: ReplyEdits.File) -> some View {
        HStack(spacing: 10) {
            Image(systemName: ReplyEditsMock.symbol(file.path))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(ReplyEditsMock.name(file.path)).scaledFont(.subheadline.weight(.medium)).lineLimit(1)
                Text(ReplyEditsMock.directory(file.path))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 6)
            FileCounts(file: file)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 50)
    }

    private func groupRow(_ group: Group) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "folder")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            Text(group.directory)
                .scaledFont(.subheadline.weight(.medium))
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 6)
            Text(ReplyEditsMock.filesLabel(group.count))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.right")
                .scaledFont(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 46)
    }
}

private struct CodeFirst: View {
    let edits: ReplyEdits

    private var lead: ReplyEdits.File? {
        edits.files.first { $0.edits == 1 && !$0.preview.lines.isEmpty } ?? edits.files.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let lead {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: ReplyEditsMock.symbol(lead.path))
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                        Text(ReplyEditsMock.relative(lead.path))
                            .scaledFont(.footnote.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.head)
                        Spacer(minLength: 6)
                        FileCounts(file: lead)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 38)
                    DiffPeek(file: lead, limit: 5)
                }
                .clipShape(.rect(cornerRadius: 14, style: .continuous))
                .appContentSurface(.standard, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            HStack(spacing: 6) {
                let others = edits.totals.files - 1
                Text(others > 0 ? "+\(ReplyEditsMock.filesLabel(others)) more" : "1 file")
                    .foregroundStyle(.secondary)
                if let lines = edits.totals.lines {
                    DiffCounts(additions: lines.additions, deletions: lines.deletions)
                }
                Spacer(minLength: 6)
                Text("Review all").foregroundStyle(.tint)
                Image(systemName: "chevron.right").scaledFont(.caption2.weight(.semibold)).foregroundStyle(.tint)
            }
            .scaledFont(.footnote.weight(.medium))
            .padding(.horizontal, 4)
            .frame(minHeight: 32)
        }
        .padding(.top, 10)
    }
}

private struct FileChips: View {
    let edits: ReplyEdits

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "pencil.line").scaledFont(.caption.weight(.semibold))
                    Text(ReplyEditsMock.filesLabel(edits.totals.files)).scaledFont(.footnote.weight(.semibold))
                }
                .foregroundStyle(.tint)
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(.tint.opacity(0.14), in: .capsule)
                ForEach(edits.files) { file in
                    HStack(spacing: 6) {
                        Image(systemName: ReplyEditsMock.symbol(file.path))
                            .scaledFont(.caption2)
                            .foregroundStyle(.secondary)
                        Text(ReplyEditsMock.name(file.path)).scaledFont(.footnote.weight(.medium)).lineLimit(1)
                        if file.edits == 1, let counts = file.preview.counts {
                            DiffCounts(additions: counts.additions, deletions: counts.deletions).scaledFont(.caption)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 34)
                    .appContentSurface(.standard, in: Capsule())
                }
                let more = edits.totals.files - edits.files.count
                if more > 0 {
                    Text("+\(more)")
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .appContentSurface(.standard, in: Capsule())
                }
            }
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .padding(.top, 10)
    }
}

#Preview("A1 · Today, collapsed") {
    ChatScreenPreview(pills: ReplyEditsMock.pills) { ReplyEditsScene { ReplyEditsView(edits: $0) } }
}

#Preview("A2 · Today, expanded") {
    ChatScreenPreview(pills: ReplyEditsMock.pills) { ReplyEditsScene { TodayExpanded(edits: $0) } }
}

#Preview("B · ChatGPT turn card") {
    ChatScreenPreview(pills: ReplyEditsMock.pills) { ReplyEditsScene { ChatGPTCard(edits: $0) } }
}

#Preview("C · ChatGPT card + inline peek") {
    ChatScreenPreview(pills: ReplyEditsMock.pills) { ReplyEditsScene { ChatGPTCard(edits: $0, peeks: true) } }
}

#Preview("D · Change card, grouped by folder") {
    ChatScreenPreview(pills: ReplyEditsMock.pills) { ReplyEditsScene { ChangeCard(edits: $0) } }
}

#Preview("E · Code first") {
    ChatScreenPreview(pills: ReplyEditsMock.pills) { ReplyEditsScene { CodeFirst(edits: $0) } }
}

#Preview("F · File chips") {
    ChatScreenPreview(pills: ReplyEditsMock.pills) { ReplyEditsScene { FileChips(edits: $0) } }
}
#Preview("A1 · Today, collapsed · 2 files") {
    ChatScreenPreview(pills: ReplyEditsMock.smallPills) { ReplyEditsScene(endsSmall: true) { ReplyEditsView(edits: $0) } }
}

#Preview("A2 · Today, expanded · 2 files") {
    ChatScreenPreview(pills: ReplyEditsMock.smallPills) { ReplyEditsScene(endsSmall: true) { TodayExpanded(edits: $0) } }
}

#Preview("B · ChatGPT turn card · 2 files") {
    ChatScreenPreview(pills: ReplyEditsMock.smallPills) { ReplyEditsScene(endsSmall: true) { ChatGPTCard(edits: $0) } }
}

#Preview("C · ChatGPT card + inline peek · 2 files") {
    ChatScreenPreview(pills: ReplyEditsMock.smallPills) { ReplyEditsScene(endsSmall: true) { ChatGPTCard(edits: $0, peeks: true) } }
}

#Preview("D · Change card, grouped by folder · 2 files") {
    ChatScreenPreview(pills: ReplyEditsMock.smallPills) { ReplyEditsScene(endsSmall: true) { ChangeCard(edits: $0) } }
}

#Preview("E · Code first · 2 files") {
    ChatScreenPreview(pills: ReplyEditsMock.smallPills) { ReplyEditsScene(endsSmall: true) { CodeFirst(edits: $0) } }
}

#Preview("F · File chips · 2 files") {
    ChatScreenPreview(pills: ReplyEditsMock.smallPills) { ReplyEditsScene(endsSmall: true) { FileChips(edits: $0) } }
}
#endif
