import Foundation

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
