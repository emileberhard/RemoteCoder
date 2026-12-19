#if DEBUG
import SwiftUI

private enum ReplyEditsMock {
    static let root = "/Users/emil/RemoteCoder/"

    static func edit(_ path: String, _ diff: String, kind: CodexAppServerV2.PatchChangeKind = .update(movePath: nil)) -> CodexAppServerV2.FileUpdateChange {
        .init(path: root + path, kind: kind, diff: diff)
    }

    static func reply(_ id: String, _ items: [[CodexAppServerV2.FileUpdateChange]], incomplete: Bool) -> ReplyEdits? {
        var turn = ConversationState.Turn(id: id)
        let ids = items.indices.map { "\(id)-\($0)" }
        for (index, changes) in items.enumerated() {
            turn.items[ids[index]] = .init(value: .fileChange(id: ids[index], changes: changes, status: .completed),
                                           completed: true, detailed: true)
        }
        turn.order = ids
        turn.terminal = true
        turn.terminalStatus = .completed
        return ReplyEdits(threadID: "thread", turn: turn, ids: ids, prompt: "Share the usage popover", incomplete: incomplete)
    }

    static let large: ReplyEdits? = {
        let first: [[CodexAppServerV2.FileUpdateChange]] = [[
            edit("RemoteCoder/UI/Accounts/AccountUsagePresentation.swift", "@@ -41 +41 @@\n-        .font(.caption)\n+        .scaledFont(.caption)\n"),
            edit("RemoteCoder/UI/Accounts/CodexUsageLimitRow.swift", "@@ -12,0 +13,1 @@\n+            .monospacedDigit()\n"),
            edit("RemoteCoder/UI/Accounts/ClaudeAccountViews.swift", "@@ -88 +88 @@\n-    UsageRing(value: usage)\n+    UsagePopoverButton(usage: usage)\n"),
        ]]
        let more = (1...19).map { index in
            edit("web-client/src/ui/accounts/usage-\(index).tsx", "@@ -\(index) +\(index) @@\n-old \(index)\n+new \(index)\n")
        }
        let again = [edit("RemoteCoder/UI/Accounts/ClaudeAccountViews.swift", "@@ -90 +90 @@\n-    .padding(8)\n+    .padding(10)\n")]
        return reply("large", first + [more, again], incomplete: true)
    }()

    static let small: ReplyEdits? = reply("small", [[
        edit("Core/Sources/RemoteCoderCore/Uploads/Retry.swift", """
        @@ -14,6 +14,8 @@ struct Retry {
        -    static let attempts = 1
        +    static let attempts = 3
        +    static let backoff: Duration = .milliseconds(400)
        +
             func run(_ upload: Upload) async throws {

        """),
        edit("Core/Tests/RemoteCoderCoreTests/Uploads/RetryTests.swift", """
        import Testing

        @Test func thirdFailureSurfaces() async {
            let retry = Retry()
            await #expect(throws: UploadError.self) { try await retry.run(.failing(times: 3)) }
        }

        """, kind: .add),
    ]], incomplete: false)
}

private struct MockReply<Edits: View>: View {
    let text: String
    @ViewBuilder let edits: Edits

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text).scaledFont(.body).fixedSize(horizontal: false, vertical: true)
            edits
        }
    }
}

private struct MockTranscript<Edits: View>: View {
    @ViewBuilder let edits: (ReplyEdits) -> Edits
    @State private var theme = AppThemeStore()

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            if let large = ReplyEditsMock.large {
                MockReply(text: "The shared popover is implemented. Browser checks passed at all three widths, and the live web preflight passed against all three gateways.") {
                    edits(large)
                }
            }
            if let small = ReplyEditsMock.small {
                MockReply(text: "Uploads now retry three times with backoff, and the new test covers the third failure.") {
                    edits(small)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background)
        .environment(theme)
    }
}

private struct TodayExpanded: View {
    let edits: ReplyEdits
    private let presentation: TranscriptRowPresentation

    init(edits: ReplyEdits, path: String? = nil) {
        self.edits = edits
        presentation = TranscriptRowPresentation(store: TranscriptRowPresentations(), rowID: edits.turnID)
        presentation.timelineExpanded = true
        presentation.previewPath = path
    }

    var body: some View {
        ReplyEditsView(edits: edits).environment(\.transcriptRowPresentation, presentation)
    }
}

private struct ChatGPTCard: View {
    let edits: ReplyEdits
    var peekPath: String?

    private var title: String { edits.totals.files == 1 ? "1 file changed" : "\(edits.totals.files) files changed" }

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
                if peekPath == file.path { peek(file) }
                Divider().padding(.leading, 14)
            }
            footer
        }
        .clipShape(.rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.separator, lineWidth: 1)
        }
    }

    private func row(_ file: ReplyEdits.File) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text((file.path as NSString).lastPathComponent)
                    .scaledFont(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(directory(file.path))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 4)
            if file.edits > 1 {
                Text("\(file.edits) edits").scaledFont(.caption).foregroundStyle(.secondary)
            } else if let counts = file.preview.counts {
                DiffCounts(additions: counts.additions, deletions: counts.deletions).scaledFont(.footnote)
            }
            if peekPath != nil {
                DisclosureChevron(isExpanded: peekPath == file.path).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
    }

    private func peek(_ file: ReplyEdits.File) -> some View {
        let rows = ChangeReviewPreparation.plainPreview(file.preview.lines)
        let digits = String(rows.compactMap { $0.newNumber ?? $0.oldNumber }.max() ?? 0).count
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                if case .line(let kind) = row.kind {
                    DiffLineView(row: row, kind: kind, gutterDigits: digits).lineLimit(3)
                }
            }
            HStack {
                Text("Open in review").scaledFont(.footnote.weight(.medium))
                Image(systemName: "arrow.up.right").scaledFont(.caption.weight(.semibold))
            }
            .foregroundStyle(.tint)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(.fill.quinary)
    }

    @ViewBuilder private var footer: some View {
        let more = edits.totals.files - edits.files.count
        VStack(alignment: .leading, spacing: 2) {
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

    private func directory(_ path: String) -> String {
        let relative = path.hasPrefix(ReplyEditsMock.root) ? String(path.dropFirst(ReplyEditsMock.root.count)) : path
        return (relative as NSString).deletingLastPathComponent
    }
}

#Preview("A1 · Today, collapsed") {
    MockTranscript { ReplyEditsView(edits: $0) }
}

#Preview("A2 · Today, expanded") {
    MockTranscript { TodayExpanded(edits: $0) }
}

#Preview("B · ChatGPT turn card") {
    MockTranscript { ChatGPTCard(edits: $0) }
}

#Preview("C · ChatGPT card + inline peek") {
    MockTranscript { edits in ChatGPTCard(edits: edits, peekPath: edits.turnID == "small" ? edits.files.first?.path : "") }
}
#endif
