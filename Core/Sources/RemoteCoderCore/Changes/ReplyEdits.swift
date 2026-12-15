import Foundation

func editOriginLabel(_ origin: String?) -> String? {
    switch origin {
    case "commit": "Committed during this reply"
    case "commitNet": "Full commit, including earlier edits"
    case "observedNet": "Net change during this reply"
    case "observed": "Changed during this reply"
    default: nil
    }
}

struct ReplyEdits: Sendable, Equatable {
    struct File: Identifiable, Sendable, Equatable {
        let path: String
        let label: String
        let edits: Int
        let origin: String?
        let preview: EditPreview
        var id: String { path }
    }

    let threadID: String
    let turnID: String
    let title: String
    let date: Date?
    let interrupted: Bool
    let incomplete: Bool
    let commands: Int
    let paths: [String]
    let files: [File]
    let totals: ChangeTotals
    let missing: Int
    let observedCount: Int
    let committedOnly: Bool
    let hasShellRecord: Bool

    init?(threadID: String, turn: ConversationState.Turn, ids: [String], prompt: String?, incomplete: Bool) {
        var changes: [String: (last: CodexAppServerV2.FileUpdateChange, count: Int)] = [:]
        var paths: [String] = []
        var commands = 0
        var missing = 0
        var partial = incomplete
        func record(_ files: [CodexAppServerV2.FileUpdateChange]) {
            for file in files {
                let count = changes[file.path]?.count ?? 0
                if count == 0 { paths.append(file.path) }
                changes[file.path] = (file, count + 1)
                if file.diff == nil && file.rcPreviewOmitted != true { missing += 1 }
            }
        }
        for id in ids {
            switch turn.items[id]?.value {
            case .fileChange(_, let files, .completed):
                record(files)
            case .commandExecution(_, _, _, let status, _, _, _, _, let edits) where status != .declined:
                commands += 1
                if let edits {
                    record(edits.changes)
                    partial = partial || edits.incomplete
                }
            default: break
            }
        }
        if let captured = turn.shellEdits {
            record(captured.changes)
            partial = partial || captured.incomplete
        }
        committedOnly = changes.values.allSatisfy { $0.count == 1 && $0.last.rcOrigin == "commit" }
        hasShellRecord = turn.shellEdits != nil
        observedCount = changes.values.count { $0.last.rcOrigin == "observed" || $0.last.rcOrigin == "observedNet" }
        guard !paths.isEmpty else { return nil }
        let names = Dictionary(grouping: paths, by: { ($0 as NSString).lastPathComponent })
        var files: [File] = []
        var lines: [ChangeTotals.Lines?] = []
        for path in paths {
            guard let change = changes[path] else { continue }
            let preview = EditPreview(change.last)
            lines.append(change.count == 1 ? preview.counts : nil)
            guard files.count < 3 else { continue }
            let name = (path as NSString).lastPathComponent
            var label = name
            if let others = names[name], others.count > 1, !path.isEmpty {
                let parts = path.split(separator: "/")
                for index in parts.indices.dropFirst() {
                    label = parts.suffix(index + 1).joined(separator: "/")
                    if !others.contains(where: { $0 != path && $0.hasSuffix("/" + label) }) { break }
                }
            }
            if case .update(let moved?) = change.last.kind {
                label += " → " + (moved as NSString).lastPathComponent
            }
            files.append(File(path: path, label: label, edits: change.count, origin: change.last.rcOrigin, preview: preview))
        }
        self.threadID = threadID
        turnID = turn.id
        let text = prompt.map { String($0.prefix(100)).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        title = text.isEmpty ? "Reply edits" : text
        date = turn.completedAt ?? turn.startedAt
        interrupted = turn.terminalStatus == .interrupted || turn.terminalStatus == .failed
        self.incomplete = partial
        self.commands = commands
        self.paths = paths
        self.files = files
        totals = ChangeTotals(counted: lines, unlistedFiles: 0, isComplete: !partial && observedCount == 0)
        self.missing = missing
    }
}

struct EditPreview: Equatable, Sendable {
    let counts: ChangeTotals.Lines?
    let lines: [DiffLine]
    let clipped: Bool
    let isMissing: Bool

    init(_ change: CodexAppServerV2.FileUpdateChange) {
        let diff = change.diff ?? ""
        let clipped = change.rcPreviewOmitted == true || diff.count >= CodexAppServerV2.FileUpdateChange.previewLimit
        self.clipped = clipped
        isMissing = change.diff == nil && change.rcPreviewOmitted != true
        var additions = 0
        var deletions = 0
        var excerpt: [DiffLine] = []
        var hasCounts = true
        switch change.kind {
        case .add, .delete:
            var content = diff.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
            if content.last?.isEmpty == true { content.removeLast() }
            let adding = change.kind == .add
            additions = adding ? content.count : 0
            deletions = adding ? 0 : content.count
            excerpt = content.prefix(6).enumerated().map { index, text in
                DiffLine(kind: adding ? .addition : .deletion, text: String(text),
                         oldNumber: adding ? nil : index + 1, newNumber: adding ? index + 1 : nil)
            }
        case .update:
            let patch = ChangeSnapshot.File(patch: diff, additions: 0, deletions: 0, omitted: nil, replacedInvalidUtf8: false)
            let hunks = UnifiedDiff.parse(patch).hunks
            hasCounts = !hunks.isEmpty
            var first: [DiffLine] = []
            for hunk in hunks {
                var inFirst = first.isEmpty
                for line in hunk.lines {
                    switch line.kind {
                    case .addition: additions += 1
                    case .deletion: deletions += 1
                    case .context:
                        if !first.isEmpty { inFirst = false }
                        continue
                    }
                    if inFirst { first.append(line) }
                }
            }
            if first.count > 6, let split = first.firstIndex(where: { $0.kind == .addition }), split > 0 {
                excerpt = Array(first.prefix(min(split, 3))) + first[split...].prefix(3)
            } else {
                excerpt = Array(first.prefix(6))
            }
        }
        lines = excerpt
        counts = !clipped && change.diff != nil && hasCounts ? .init(additions: additions, deletions: deletions) : nil
    }
}

struct EditActivity {
    private var writing: [String: CodexAppServerV2.FileUpdateChange] = [:]
    private var applying = false
    private var written = Set<String>()
    private var failures: [String: (sequence: Int, title: String)] = [:]
    private var sequence = 0

    mutating func record(_ changes: [CodexAppServerV2.FileUpdateChange], status: CodexAppServerV2.PatchApplyStatus) {
        switch status {
        case .inProgress:
            applying = true
            for change in changes { writing[change.path] = change }
        case .completed:
            for change in changes {
                written.insert(change.path)
                failures[change.path] = nil
            }
        case .failed, .declined:
            if changes.isEmpty { failures[""] = (sequence, Self.title([], status: status)) }
            for change in changes {
                failures[change.path] = (sequence, Self.title([change], status: status))
                sequence += 1
            }
        }
    }

    func heading(live: Bool) -> String? {
        if live, applying { return Self.title(Array(writing.values), status: .inProgress) }
        if let latest = failures.values.max(by: { $0.sequence < $1.sequence }) { return latest.title }
        guard live, !written.isEmpty else { return nil }
        return written.count == 1 ? "Thinking · 1 file edited" : "Thinking · \(written.count) files edited"
    }

    static func title(_ changes: [CodexAppServerV2.FileUpdateChange], status: CodexAppServerV2.PatchApplyStatus) -> String {
        let file = changes.count == 1 ? changes.first : nil
        let name = file.map { ($0.path as NSString).lastPathComponent } ?? (changes.isEmpty ? "files" : "\(changes.count) files")
        switch status {
        case .failed: return "Couldn’t edit \(name)"
        case .declined: return "Edit declined · \(name)"
        case .completed, .inProgress:
            let active = status == .inProgress
            switch file?.kind {
            case .add: return (active ? "Creating " : "Created ") + name
            case .delete: return (active ? "Deleting " : "Deleted ") + name
            default: return (active ? "Editing " : "Edited ") + name
            }
        }
    }
}
