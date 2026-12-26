import Foundation
import Observation

@MainActor
@Observable
final class ChangeReviewModel {
    enum Scope: Hashable {
        case turn(String), chat

        var turnID: String? {
            if case .turn(let id) = self { id } else { nil }
        }
    }

    enum State {
        case loading
        case ready(ChangeReview)
        case failed(String)
    }

    let conversation: String
    private(set) var turnID: String?
    private(set) var scope = Scope.chat
    private(set) var openedFile: TurnEdits.File.ID?
    private(set) var state = State.loading
    private(set) var isRefreshing = false
    private(set) var refreshFailed = false
    private(set) var collapsedFiles: [ReviewedFile.ID: Bool] = [:]
    private(set) var notes: [ReviewNote.Anchor: ReviewNoteDraft] = [:]
    var focusedNote: ReviewNote.Anchor?
    @ObservationIgnored private let client: GatewayClient
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private let logger = AppLogger(category: "ChangeReview")

    init(conversation: String, client: GatewayClient) {
        self.conversation = conversation
        self.client = client
    }

    func reviews(conversation: String?, through client: GatewayClient) -> Bool {
        self.conversation == conversation && self.client === client
    }

    func open(turnID: String?, file: TurnEdits.File.ID?) {
        self.turnID = turnID
        selectFile(file)
        focusedNote = nil
        show(turnID.map(Scope.turn) ?? .chat)
    }

    func selectFile(_ id: TurnEdits.File.ID?) {
        openedFile = id
        if let id { collapsedFiles[id] = false }
    }

    var needsRead: Bool {
        if case .loading = state { return !isRefreshing }
        return false
    }

    var selectedScope: Scope {
        get { scope }
        set {
            guard newValue != scope else { return }
            openedFile = nil
            show(newValue)
        }
    }

    private func show(_ scope: Scope) {
        if scope != self.scope {
            self.scope = scope
            state = .loading
        }
        refresh()
    }

    func refresh() {
        loading?.cancel()
        revision += 1
        let revision = revision
        isRefreshing = true
        loading = Task { [weak self, client, conversation, scope] in
            let result: State
            do {
                let edits = try await client.readEdits(threadID: conversation, turnID: scope.turnID)
                result = .ready(await ChangeReviewPreparation.prepare(edits, turnID: scope.turnID, revision: revision))
            } catch is CancellationError {
                return
            } catch GatewayClient.ClientError.serverError(_, let code?) where code == -32601 || code == -32600 {
                result = .failed("Update RemoteCoder on this host to review changes.")
            } catch {
                result = .failed(error.localizedDescription)
            }
            guard let self, self.revision == revision, !Task.isCancelled else { return }
            self.finish(result)
        }
    }

    private func finish(_ result: State) {
        isRefreshing = false
        refreshFailed = false
        switch (state, result) {
        case (.ready, .failed(let message)):
            logger.notice("Refreshing changes failed: \(message)")
            refreshFailed = true
            return
        case (_, .failed(let message)):
            logger.notice("Reading changes failed: \(message)")
        default:
            break
        }
        state = result
    }

    func stop() {
        focusedNote = nil
        loading?.cancel()
        loading = nil
        isRefreshing = false
    }

    func isCollapsed(_ file: ReviewedFile) -> Bool {
        collapsedFiles[file.id] ?? (file.rows.count > Self.collapsedLineCount)
    }

    func toggleCollapsed(_ file: ReviewedFile) {
        collapsedFiles[file.id] = !isCollapsed(file)
    }

    func setAllCollapsed(_ collapsed: Bool) {
        guard case .ready(let review) = state else { return }
        for file in review.files { collapsedFiles[file.id] = collapsed }
    }

    func comment(on anchor: ReviewNote.Anchor) {
        if notes[anchor] == nil { notes[anchor] = ReviewNoteDraft(anchor: anchor) }
        focusedNote = anchor
    }

    func delete(_ anchor: ReviewNote.Anchor) {
        notes[anchor] = nil
        if focusedNote == anchor { focusedNote = nil }
    }

    var writtenNoteCount: Int {
        notes.values.count(where: \.isWritten)
    }

    func writtenNoteCount(in files: Set<TurnEdits.File.ID>) -> Int {
        notes.values.count { $0.isWritten && files.contains($0.anchor.file) }
    }

    func noteCount(in file: ReviewedFile) -> Int {
        notes.keys.count { $0.file == file.id }
    }

    func notes(outside review: ChangeReview?) -> [ReviewNoteDraft] {
        sortedNotes.filter { review?.contains($0.anchor) != true }
    }

    func commentsPrompt() -> String? {
        ReviewNote.prompt(sortedNotes.map { ReviewNote(anchor: $0.anchor, text: $0.text) })
    }

    func clearNotes() {
        notes = [:]
        focusedNote = nil
    }

    private var sortedNotes: [ReviewNoteDraft] {
        notes.values.sorted {
            ($0.anchor.file.checkout, $0.anchor.file.path, $0.anchor.line) < ($1.anchor.file.checkout, $1.anchor.file.path, $1.anchor.line)
        }
    }

    private static let collapsedLineCount = 400
}

@MainActor
@Observable
final class ReviewNoteDraft: Identifiable {
    let id = UUID()
    let anchor: ReviewNote.Anchor
    var text = ""

    init(anchor: ReviewNote.Anchor) {
        self.anchor = anchor
    }

    var isWritten: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

#if DEBUG
extension ChangeReviewModel {
    func showPreview(_ state: State, turnID: String?, notes: [ReviewNote] = []) {
        self.state = state
        self.turnID = turnID
        scope = turnID.map(Scope.turn) ?? .chat
        self.notes = Dictionary(uniqueKeysWithValues: notes.map { note in
            let draft = ReviewNoteDraft(anchor: note.anchor)
            draft.text = note.text
            return (note.anchor, draft)
        })
    }
}
#endif
