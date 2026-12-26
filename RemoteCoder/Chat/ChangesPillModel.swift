import Observation

@MainActor
@Observable
final class ChangesPillModel {
    private(set) var threadID: String?
    private(set) var edits: TurnEdits?
    private(set) var isVisible = false

    func show(_ edits: TurnEdits?, threadID: String?) {
        guard threadID != self.threadID || edits?.turnId != self.edits?.turnId || edits?.revision != self.edits?.revision else { return }
        self.threadID = threadID
        self.edits = edits
        let visible = edits.map { !$0.files.isEmpty || !$0.complete } ?? false
        if visible != isVisible { isVisible = visible }
    }
}

#if DEBUG
extension ChangesPillModel {
    convenience init(previewing edits: TurnEdits?) {
        self.init()
        show(edits, threadID: "preview")
    }
}
#endif
