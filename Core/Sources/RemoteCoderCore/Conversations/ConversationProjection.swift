import Foundation
import OSLog

struct ConversationSnapshot: Sendable {
    let conversationID: UUID
    let ownerID: UUID
    let threadID: String?
    let revision: UInt64
    let messages: [ChatMessage]
    let timelines: [JobTimeline]
    let stream: TranscriptStream
    let lastTurnCompletedAt: Int64?
    var forkBoundaries: [UUID: ForkBoundary] = [:]
    var editBases: [UUID: MessageEditBase] = [:]
    var questionPrompts: [String: QuestionPrompt] = [:]
    var questionCoverage: QuestionHostSnapshot.Coverage = .unavailable
    /// Derived from the host replica and local delivery receipts, never a viewport.
    var pendingQuestion: QuestionPrompt? = nil
    var compaction: ConversationCompaction? = nil
    var visuals = VisualCatalog.empty
    var reachesNewestTurn = true
    var newestTurnEdits: TurnEdits?
    var canPrefetchOlder = false
    var presentationRows = TranscriptPresentationRows(rowIDs: [])

    var items: [ChatStreamItem] { stream.items }
}

enum MessageEditBase: Hashable, Sendable {
    case threadStart
    case afterTurn(String)
}

enum ForkBoundary: Hashable, Sendable {
    case turnEnd(String)
    case item(turnID: String, itemID: String)

    var isTurnEnd: Bool {
        if case .turnEnd = self { true } else { false }
    }
}

enum ConversationProjection {
    struct Memo: Sendable {
        fileprivate struct Inputs: Equatable, Sendable {
            let conversationID: UUID
            let threadID: String?
            let expandedTimelineAnchors: Set<String>
            let windowStamp: UInt64
            let order: TurnOrder
            let deliveries: [UUID: DeliveryInput]
        }

        fileprivate enum TurnOrder: Equatable, Sendable {
            case history
            case mixed([String], membershipStamp: UInt64, history: [String]?, hasOlder: Bool)

            init(_ state: ConversationState) {
                if let window = state.window, window.isLoaded, window.turns.count == state.order.count,
                   window.turns.elementsEqual(state.order, by: { $0.id == $1 }) {
                    self = .history
                } else {
                    self = .mixed(state.order, membershipStamp: state.turns.membershipStamp,
                                  history: state.window?.turns.map(\.id), hasOlder: state.window?.older != nil)
                }
            }
        }

        fileprivate struct DeliveryInput: Equatable, Sendable {
            let status: ConversationState.Submission.Status
            let isQueued: Bool
            let error: String?
        }

        fileprivate struct TurnKey: Equatable, Sendable {
            let stamp: UInt64
            let historyBase: MessageEditBase?
        }

        fileprivate struct Entry: Sendable {
            let key: TurnKey
            let rows: [Row]
            let messages: [ChatMessage]
            let timelines: [JobTimeline]
            let forkBoundaries: [UUID: ForkBoundary]
            let editCandidate: EditCandidate?
            let isFinished: Bool
            let hasQuestions: Bool
            let userContentIDs: Set<String>
            let presentationRowIDs: Set<String>
            let publications: [PublishedVisual]
            let visualIndices: [Int]
        }

        fileprivate struct Row: Sendable {
            var item: ChatStreamItem
            var ordinal: Int64? = nil
            var endsVoiceCall = false
        }

        fileprivate struct EditCandidate: Sendable {
            let messageID: UUID
            let base: MessageEditBase
        }

        fileprivate struct UserContent: Sendable {
            let source: [CodexAppServerV2.UserInput]
            let parsesVoice: Bool
            let text: String
            let attachments: [MessageAttachment]
            let inline: InlineMessageContent?
            let replies: [QuestionReply]?
            let visualContexts: [VisualContext]
            let voiceMessages: [RealtimeVoiceMessagePresentation]
        }

        fileprivate var revision: UInt64?
        fileprivate var userContents: [String: UserContent] = [:]
        fileprivate var visualPublications: [PublishedVisual] = []
        fileprivate var visualCatalog = VisualCatalog.empty
        fileprivate var inputs: Inputs?
        fileprivate var entries: [String: Entry] = [:]
        fileprivate(set) var projectedTurnCount = 0
        fileprivate var presentationRows = TranscriptPresentationRows(rowIDs: [])
        fileprivate var rowsMatchEntries = true
        fileprivate var stream = TranscriptStream.empty

        mutating func replace(with prepared: Memo, currentRevision: UInt64) {
            guard prepared.revision == currentRevision else { return }
            self = prepared
        }
    }

    struct Publication: Sendable {
        private var memo = Memo()
        private var publishedRows = TranscriptPresentationRows(rowIDs: [])
        private var publishedStream = TranscriptStream.empty
        private var publishedRevision: UInt64?

        var preparationMemo: Memo {
            var prepared = memo
            prepared.presentationRows = publishedRows
            prepared.rowsMatchEntries = publishedRevision == memo.revision
            prepared.stream = publishedStream
            return prepared
        }

        mutating func apply(_ prepared: (snapshot: ConversationSnapshot, memo: Memo), currentRevision: UInt64) -> ConversationSnapshot? {
            memo.replace(with: prepared.memo, currentRevision: currentRevision)
            guard publishedRevision.map({ prepared.snapshot.revision > $0 }) ?? true else { return nil }
            var snapshot = prepared.snapshot
            if snapshot.presentationRows.identity != publishedRows.identity,
               snapshot.presentationRows.rowIDs != publishedRows.rowIDs {
                publishedRows = snapshot.presentationRows
            }
            snapshot.presentationRows = publishedRows
            publishedStream = snapshot.stream
            publishedRevision = snapshot.revision
            return snapshot
        }
    }

    nonisolated static let signposter = OSSignposter(subsystem: "RemoteCoder", category: "History")

    @concurrent
    static func render(_ state: ConversationState, memo: Memo, signposter: OSSignposter) async -> (snapshot: ConversationSnapshot, memo: Memo) {
        let interval = signposter.beginInterval("ConversationProjection", id: signposter.makeSignpostID(),
            "revision=\(state.revision) turns=\(state.order.count)")
        var memo = memo
        let snapshot = project(state, memo: &memo)
        signposter.endInterval("ConversationProjection", interval, "projected=\(memo.projectedTurnCount)")
        return (snapshot, memo)
    }

    static func project(_ state: ConversationState) -> ConversationSnapshot {
        var memo = Memo()
        return project(state, memo: &memo)
    }

    static func project(_ state: ConversationState, memo: inout Memo) -> ConversationSnapshot {
        var deliveries = state.submissions.compactMapValues { submission in
            submission.message.wasSteered || submission.queue != nil || sendDelivery(submission.status) != nil
                ? Memo.DeliveryInput(status: submission.status, isQueued: submission.queue != nil,
                                     error: submission.deliveryError) : nil
        }
        if let hold = state.queueHold, let input = deliveries[hold.messageID], input.isQueued, input.status == .queued,
           input.error == nil {
            deliveries[hold.messageID] = Memo.DeliveryInput(status: input.status, isQueued: true, error: "Paused: \(hold.message)")
        }
        let inputs = Memo.Inputs(conversationID: state.conversationID, threadID: state.threadID,
            expandedTimelineAnchors: state.expandedTimelineAnchors,
            windowStamp: state.windowStamp, order: Memo.TurnOrder(state), deliveries: deliveries)
        let sameInputs = memo.inputs == inputs
        let reusable = sameInputs ? memo.entries : [:]
        var sameMembership = sameInputs && memo.rowsMatchEntries && reusable.count == state.order.count
        var userContents = memo.inputs?.conversationID == inputs.conversationID && memo.inputs?.threadID == inputs.threadID
            ? memo.userContents : [:]
        var entries: [String: Memo.Entry] = [:]
        var projectedTurnCount = 0
        var rows: [Memo.Row] = []
        var messages: [ChatMessage] = []
        var timelines: [JobTimeline] = []
        var forkBoundaries: [UUID: ForkBoundary] = [:]
        var editCandidates: [Memo.EditCandidate] = []
        var prompts = state.questionPrompts
        let pendingQuestion = prompts.values.filter(\.isPending).min { ($0.record?.ordinal ?? 0) < ($1.record?.ordinal ?? 0) }
        let threadID = state.threadID ?? state.conversationID.uuidString
        var publications: [PublishedVisual] = []
        var visualIndices: [Int] = []
        if let edge = state.window?.olderEdge { rows.append(Memo.Row(item: .historyEdge(edge))) }
        var historyBase: MessageEditBase? = inputs.order == .history && state.window?.older == nil ? .threadStart : nil
        for turnID in state.order {
            guard let turn = state.turns[turnID], let stamp = state.turns.stamp(of: turnID) else { continue }
            let key = Memo.TurnKey(stamp: stamp, historyBase: historyBase)
            if inputs.order == .history { historyBase = .afterTurn(turnID) }
            let entry: Memo.Entry
            let previous = reusable[turnID]
            if let previous, previous.key == key {
                entry = previous
            } else {
                entry = projectTurn(turn, key: key, state: state, threadID: threadID, deliveries: deliveries, userContents: &userContents)
                projectedTurnCount += 1
                sameMembership = sameMembership && previous?.userContentIDs == entry.userContentIDs
                    && previous?.presentationRowIDs == entry.presentationRowIDs
            }
            entries[turnID] = entry
            visualIndices.append(contentsOf: entry.visualIndices.map { rows.count + $0 })
            if entry.hasQuestions || state.compaction?.turnID == turnID {
                for var row in entry.rows {
                    switch row.item {
                    case .question(let local):
                        let prompt = prompts[local.itemID] ?? local
                        prompts[prompt.itemID] = prompt
                        row.item = .question(prompt)
                    case .compaction(var marker):
                        if let current = state.compaction, current.turnID == turnID,
                           current.itemID == marker.compaction.itemID {
                            let canonical = marker.compaction
                            marker.compaction = current
                            // Runtime activity owns liveness; a retained transient
                            // running phase cannot animate an inactive history item.
                            if current.phase == .running || canonical.phase == .completed {
                                marker.compaction.phase = canonical.phase
                            }
                            marker.compaction.turnFinished = current.turnFinished || canonical.turnFinished
                        }
                        row.item = .compaction(marker)
                    default: break
                    }
                    rows.append(row)
                }
            } else {
                rows.append(contentsOf: entry.rows)
            }
            publications.append(contentsOf: entry.publications)
            messages.append(contentsOf: entry.messages)
            timelines.append(contentsOf: entry.timelines)
            forkBoundaries.merge(entry.forkBoundaries) { current, _ in current }
            if let candidate = entry.editCandidate { editCandidates.append(candidate) }
        }
        var editBases: [UUID: MessageEditBase] = [:]
        for candidate in editCandidates {
            if case .afterTurn(let previous) = candidate.base, entries[previous]?.isFinished != true { continue }
            editBases[candidate.messageID] = candidate.base
        }
        var presentationRows = memo.presentationRows
        if !sameMembership || entries.count != reusable.count {
            var retainedUserIDs = Set<String>(minimumCapacity: userContents.count)
            var presentationRowIDs = Set<String>(minimumCapacity: rows.count)
            for entry in entries.values {
                retainedUserIDs.formUnion(entry.userContentIDs)
                presentationRowIDs.formUnion(entry.presentationRowIDs)
            }
            userContents = userContents.filter { retainedUserIDs.contains($0.key) }
            if presentationRows.rowIDs != presentationRowIDs {
                presentationRows = TranscriptPresentationRows(rowIDs: presentationRowIDs)
            }
        }
        let coversNewest = state.hasVerifiedNewestHistory
        let coversOldest = state.window.map { $0.isLoaded && $0.older == nil } ?? false
        let catalog: VisualCatalog
        if memo.inputs?.conversationID == inputs.conversationID, memo.inputs?.threadID == inputs.threadID,
           memo.visualPublications == publications, memo.visualCatalog.coversNewestHistory == coversNewest,
           memo.visualCatalog.coversOldestHistory == coversOldest {
            catalog = memo.visualCatalog
        } else {
            catalog = VisualCatalog.assemble(publications: publications, coversNewestHistory: coversNewest,
                                             coversOldestHistory: coversOldest)
        }
        for index in visualIndices {
            guard case .visual(var row) = rows[index].item,
                  catalog.visual(titled: row.title)?.latest != row.version else { continue }
            row.placement = .earlier
            rows[index].item = .visual(row)
        }
        let previousStream = memo.stream
        memo = Memo(revision: state.revision, userContents: userContents,
                    visualPublications: publications, visualCatalog: catalog, inputs: inputs, entries: entries,
                    projectedTurnCount: projectedTurnCount, presentationRows: presentationRows)
        // Admission can precede the first canonical item. Replace this provisional
        // row when that exact item arrives; never pin an off-page item to the tail.
        if let current = state.compaction, current.itemID == nil, let requestID = current.requestID,
           state.window?.newer == nil {
            rows.append(Memo.Row(item: .compaction(CompactionMarker(id: "compaction-request-\(requestID)", compaction: current))))
        }
        if let edge = state.window?.newerEdge { rows.append(Memo.Row(item: .historyEdge(edge))) }
        for index in rows.indices where rows[index].endsVoiceCall {
            let end = rows[index]
            guard let endOrdinal = end.ordinal,
                  let insertion = rows[..<index].firstIndex(where: { row in
                      row.ordinal.map { $0 > endOrdinal } == true
                  }) else { continue }
            rows.remove(at: index)
            rows.insert(end, at: insertion)
        }
        let stream = TranscriptStream(rows.map(\.item), following: previousStream)
        memo.stream = stream
        return ConversationSnapshot(conversationID: state.conversationID, ownerID: state.ownerID, threadID: state.threadID,
                                    revision: state.revision, messages: messages, timelines: timelines, stream: stream,
                                    lastTurnCompletedAt: state.lastTurnCompletedAt,
                                    forkBoundaries: forkBoundaries, editBases: editBases, questionPrompts: prompts, questionCoverage: state.questions?.coverage ?? .unavailable, pendingQuestion: pendingQuestion, compaction: state.compaction,
                                    visuals: catalog,
                                    reachesNewestTurn: state.window?.newer == nil,
                                    newestTurnEdits: state.order.last { !ConversationState.isLocalTurnID($0) }.flatMap { state.turns[$0]?.edits },
                                    canPrefetchOlder: state.window.map { $0.olderEdge != nil && $0.hasRoomToPrefetch } ?? false,
                                    presentationRows: presentationRows)
    }

    private static func projectTurn(_ turn: ConversationState.Turn, key: Memo.TurnKey, state: ConversationState, threadID: String,
                                    deliveries: [UUID: Memo.DeliveryInput], userContents: inout [String: Memo.UserContent]) -> Memo.Entry {
        var rows: [Memo.Row] = []
        var messages: [ChatMessage] = []
        var timelines: [JobTimeline] = []
        var forkBoundaries: [UUID: ForkBoundary] = [:]
        var editCandidate: Memo.EditCandidate?
        var hasQuestions = false
        let ids = orderedVisibleIDs(in: turn, state: state)
        var latestPublication: [Data: String] = [:]
        var lastCompactionID: String?
        var publications: [PublishedVisual] = []
        var visualIndices: [Int] = []
        for id in ids {
            guard let item = turn.items[id]?.value else { continue }
            if case .contextCompaction = item { lastCompactionID = id }
            guard let publication = item.publishedVisual else { continue }
            latestPublication[Data(publication.title.utf8)] = id
            publications.append(PublishedVisual(title: publication.title, version: VisualVersion(
                reference: publication.reference, itemID: id)))
        }
        let turnID = turn.id
        let jobID = GatewayNotificationRouting.jobID(threadID: threadID, turnID: turnID)
        let showsTurn = state.showsTurn(turn)
        let showsLiveTail = turn.isActive && state.window?.newer == nil
        if showsTurn, let change = turn.harnessSwitch {
            rows.append(Memo.Row(item: .harnessSwitch(HarnessSwitchMarker(turnID: turnID, change: change))))
        }
        if showsTurn, turn.hasDiscardedLiveItems {
            rows.append(Memo.Row(item: .historyEdge(HistoryEdge(kind: .reload(turnID: turnID), cursor: nil))))
        }
        var pendingVisuals: [String: VisualRow] = [:]
        var events: [JobTimelineEvent] = []
        var latestWrites: [String: Int] = [:]
        for (index, id) in ids.enumerated() {
            if case .fileChange(_, let files, .completed) = turn.items[id]?.value {
                for file in files { latestWrites[file.path] = index }
            }
        }
        var edits = EditActivity()
        var firstEvent: ConversationState.Item?
        var queuedSteers: [ChatMessage] = []
        var precedingBoundary: (id: String, date: Date)?
        var hasInput = false
        var hasReply = false
        var hasCompaction = false
        var endsWithRunningCompaction = false

        func append(_ item: ChatStreamItem, from record: ConversationState.Item?) {
            rows.append(Memo.Row(item: item, ordinal: record?.position))
        }

        func flushEvents(before next: Date?, terminal: Bool) {
            guard !events.isEmpty || (terminal && showsLiveTail && !endsWithRunningCompaction) else { return }
            let boundary = precedingBoundary?.id ?? "start"
            let id = "\(jobID)-seg-\(boundary)"
            let precedingDate = precedingBoundary?.date == .distantPast ? nil : precedingBoundary?.date
            let followingDate = next == .distantPast ? nil : next
            let started = JobTimelineSpan.startedAt(precedingMessageDate: precedingDate, events: events)
            let end = JobTimelineSpan.completedAt(followingMessageDate: terminal ? turn.completedAt : followingDate,
                                                  events: events, isRunning: terminal && showsLiveTail)
            let active = terminal && showsLiveTail
            let timeline = JobTimeline(id: id, startedAt: started,
                anchorDate: precedingDate ?? started ?? .distantPast, completedAt: active ? nil : end,
                isLive: active, isExpanded: state.expandedTimelineAnchors.contains(id)
                    || events.contains { state.expandedTimelineAnchors.contains($0.id) }, events: events,
                editHeading: edits.heading(live: active))
            edits = EditActivity()
            timelines.append(timeline)
            append(.timeline(timeline), from: firstEvent)
            events.removeAll(keepingCapacity: true)
            firstEvent = nil
        }

        var images: [ViewedMedia] = []
        var firstImageOrdinal: Int64?
        var lastImageDate: Date?

        func collect(_ image: ViewedMedia, from record: ConversationState.Item) {
            if images.isEmpty { firstImageOrdinal = record.position }
            images.append(image)
            lastImageDate = record.date
        }

        func flushImages() {
            guard let last = images.last else { return }
            flushEvents(before: lastImageDate, terminal: false)
            let id = "\(jobID)-photos-\(precedingBoundary?.id ?? "start")"
            rows.append(Memo.Row(item: .viewedImages(id: id, images: images), ordinal: firstImageOrdinal))
            precedingBoundary = (last.rowID, lastImageDate ?? .distantPast)
            images = []
        }

        func flush(before next: Date?, terminal: Bool) {
            flushImages()
            flushEvents(before: next, terminal: terminal)
        }

        for (index, id) in ids.enumerated() {
            guard let record = turn.items[id] else { continue }
            if case .userMessage(_, let content, _, _, _, .agent(let input)?) = record.value,
               content.count == 1, case .text(let original, _) = content.first {
                flush(before: record.date, terminal: false)
                hasInput = true
                endsWithRunningCompaction = false
                let row = AgentInputRow(itemID: id, threadID: threadID, turnID: turnID, input: input, original: original)
                append(.agentInput(row), from: record)
                precedingBoundary = (row.id, record.date ?? .distantPast)
                continue
            }
            let projectedMessage = message(record, threadID: threadID, turnID: turnID,
                wasSteered: hasInput, userContents: &userContents)
            if record.localMessage == nil, let voiceMessages = userContents[id]?.voiceMessages {
                for (offset, voice) in voiceMessages.enumerated() {
                    let endsCall = if case .transcriptTail = voice { true } else { false }
                    let eventID = endsCall && offset == 0 ? "\(jobID)-\(id)" : "\(jobID)-\(id)-voice-\(offset)"
                    guard let event = ConversationItemPresentation.voiceActivity(voice, id: eventID,
                        sequence: index, timestamp: record.date) else { continue }
                    flush(before: record.date, terminal: false)
                    let activity = ChatStreamItem.activity(event)
                    rows.append(Memo.Row(item: activity, ordinal: record.position, endsVoiceCall: endsCall))
                    precedingBoundary = (activity.id, record.date ?? .distantPast)
                }
            }
            if var message = projectedMessage {
                if message.wasSteered, record.isLocal {
                    message.delivery = steerDelivery(deliveries[message.id]?.status, turnIsActive: turn.isActive)
                    message.deliveryError = deliveries[message.id]?.error
                    queuedSteers.append(message)
                    continue
                }
                var boundaryDate = message.date
                if message.role == .user {
                    hasInput = true
                    let wasSent = !record.isLocal
                        || deliveries[message.id].map { $0.status == .accepted || $0.status == .confirmed } ?? true
                    if !message.wasSteered, wasSent, message.canonicalTurnID != nil,
                       message.restorableComposerContent != nil, let base = key.historyBase ?? state.editBase(ofTurn: turnID) {
                        editCandidate = Memo.EditCandidate(messageID: message.id, base: base)
                    }
                    if message.wasSteered { message.delivery = .steered }
                    else if record.isLocal, let input = deliveries[message.id] {
                        message.delivery = input.isQueued ? queueDelivery(input.status) : sendDelivery(input.status)
                        message.deliveryError = input.error
                    }
                    if let receivedAtMs = record.completedAtMs {
                        boundaryDate = Date(timeIntervalSince1970: TimeInterval(receivedAtMs) / 1000)
                    }
                }
                flush(before: boundaryDate, terminal: false)
                endsWithRunningCompaction = false
                if let questions = record.value.asyncQuestions {
                    messages.append(message)
                    // A question is content the user acts on, not a reply bubble.
                    let prompt = QuestionPrompt(itemID: record.value.id, turnID: turnID, date: record.date,
                        questions: questions.map(QuestionPrompt.Question.init))
                    append(.question(prompt), from: record)
                    hasQuestions = true
                    precedingBoundary = (ChatStreamItem.questionRowID(itemID: prompt.itemID), message.date)
                    continue
                }
                for part in message.placingVisuals(from: &pendingVisuals) {
                    if case .message(let fragment) = part { messages.append(fragment) }
                    if case .visual = part { visualIndices.append(rows.count) }
                    append(part, from: record)
                }
                if message.role == .codex { hasReply = true }
                precedingBoundary = (message.id.uuidString, boundaryDate)
                if message.role == .codex, let canonicalTurnID = message.canonicalTurnID,
                   record.completed, record.detailed, !record.isLocal {
                    if index == ids.count - 1, turn.terminalStatus == .completed, !turn.isActive,
                       state.window.map({ $0.newer == nil || $0.turns.last?.id != turnID }) ?? true {
                        forkBoundaries[message.id] = .turnEnd(canonicalTurnID)
                    } else if let itemID = message.canonicalItemID, !record.value.isAsyncDelivery {
                        forkBoundaries[message.id] = .item(turnID: canonicalTurnID, itemID: itemID)
                    }
                }
            } else if case .imageView(let itemID, let path, let received) = record.value {
                let image = ViewedMedia(itemID: itemID, index: 0, path: received?.path ?? path,
                                        caption: URL(fileURLWithPath: path).lastPathComponent)
                collect(image, from: record)
                endsWithRunningCompaction = false
            } else if case .contextCompaction(let itemID) = record.value {
                guard record.completed || id == lastCompactionID else { continue }
                flush(before: record.date, terminal: false)
                let phase: ConversationCompaction.Phase
                if record.completed { phase = .completed }
                else if turn.terminalStatus == .failed { phase = .failed(turn.terminalError ?? "Compaction failed. Try again.") }
                else if turn.terminalStatus == .interrupted { phase = .interrupted }
                else { phase = showsLiveTail ? .running : .unconfirmed }
                let marker = CompactionMarker(id: "compaction-\(jobID)-\(itemID)",
                    compaction: ConversationCompaction(turnID: turnID, itemID: itemID, phase: phase, turnFinished: turn.terminal))
                append(.compaction(marker), from: record)
                precedingBoundary = (marker.id, record.date ?? .distantPast)
                hasCompaction = true
                endsWithRunningCompaction = !record.completed
            } else if let event = record.activity ?? ConversationItemPresentation.event(
                jobID: jobID, sequence: index, timestamp: record.date, item: record.value, completed: record.completed) {
                let toolMedia = record.value.toolMedia
                let publication = record.value.publishedVisual.flatMap {
                    latestPublication[Data($0.title.utf8)] == id ? $0 : nil
                }
                if toolMedia?.media.first?.mimeType.hasPrefix("image/") != true || publication.map({ $0.marker == nil }) == true {
                    flushImages()
                }
                if events.isEmpty { firstEvent = record }
                if case .fileChange(let itemID, let changes, let status) = record.value {
                    if status == .failed || status == .declined {
                        let unresolved = changes.filter { latestWrites[$0.path, default: -1] < index }
                        if changes.isEmpty || !unresolved.isEmpty { edits.record(unresolved, status: status) }
                    } else { edits.record(changes, status: status) }
                    if changes.count > 1 {
                        for (offset, change) in changes.enumerated() {
                            let part = offset == 0 ? itemID : "\(itemID)-file-\(offset)"
                            if let file = ConversationItemPresentation.event(jobID: jobID, sequence: index, timestamp: record.date,
                                item: .fileChange(id: part, changes: [change], status: status)) {
                                events.append(file)
                            }
                        }
                    } else { events.append(event) }
                } else { events.append(event) }
                endsWithRunningCompaction = false
                if let publication {
                    let version = VisualVersion(reference: publication.reference, itemID: id)
                    let visual = VisualRow(title: publication.title, turnID: ConversationState.isLocalTurnID(turnID) ? nil : turnID,
                                           version: version, placement: .latest)
                    if let marker = publication.marker {
                        pendingVisuals[marker] = visual
                    } else {
                        hasReply = true
                        flush(before: record.date, terminal: false)
                        visualIndices.append(rows.count)
                        append(.visual(visual), from: record)
                        precedingBoundary = (visual.rowID, record.date ?? .distantPast)
                    }
                }
                if let (tool, media) = toolMedia {
                    for (index, entry) in media.enumerated() {
                        let viewed = ViewedMedia(itemID: record.value.id, index: index, path: entry.path,
                                                 caption: entry.name ?? tool)
                        if entry.mimeType.hasPrefix("image/") {
                            collect(viewed, from: record)
                        } else {
                            flush(before: record.date, terminal: false)
                            append(.viewedDocument(viewed), from: record)
                            precedingBoundary = (viewed.rowID, record.date ?? .distantPast)
                        }
                    }
                }
            }
        }
        flush(before: nil, terminal: true)
        let isOnlyCallEnd = !rows.isEmpty && rows.allSatisfy(\.endsVoiceCall)
        let showsEnd = showsTurn && !(state.window?.newer != nil && state.window?.turns.last?.id == turnID)
        let isPartial = turn.hasDiscardedLiveItems || (state.window?.older != nil &&
            state.window?.turns.first?.id == turnID && messages.first?.role != .user)
        let lacksReply = !ids.isEmpty && !isPartial && !hasReply && !isOnlyCallEnd && !(hasCompaction && timelines.isEmpty)
        if showsEnd, let outcome = outcome(of: turn, lacksReply: lacksReply) {
            rows.append(Memo.Row(item: .turnOutcome(outcome)))
        }
        if showsEnd, turn.terminal, !turn.isActive, !ConversationState.isLocalTurnID(turnID),
           let edits = turn.edits, let footprint = ChangeFootprint(edits) {
            rows.append(Memo.Row(item: .changeFootprint(footprint)))
        }
        for message in queuedSteers {
            messages.append(message)
            rows.append(Memo.Row(item: .message(message)))
        }
        let presentationRowIDs = Set(rows.map(\.item.id)).union(timelines.flatMap {
            $0.events.map { ChatStreamItem.activityRowID(eventID: $0.id) }
        })
        let isFinished = !ConversationState.isLocalTurnID(turnID) && turn.terminal && !turn.isActive
            && turn.terminalStatus.map { $0 != .inProgress } == true
        return Memo.Entry(key: key, rows: rows, messages: messages, timelines: timelines,
                          forkBoundaries: forkBoundaries, editCandidate: editCandidate, isFinished: isFinished,
                          hasQuestions: hasQuestions,
                          userContentIDs: Set(ids.filter { id in
                              if case .userMessage = turn.items[id]?.value { true } else { false }
                          }), presentationRowIDs: presentationRowIDs, publications: publications, visualIndices: visualIndices)
    }

    private static func outcome(of turn: ConversationState.Turn, lacksReply: Bool) -> TurnOutcome? {
        guard turn.reportsOutcome else { return nil }
        let date = turn.completedAt ?? .distantPast
        if turn.terminalStatus == .failed { return TurnOutcome(turnID: turn.id, kind: .failed(message: turn.terminalError), date: date) }
        return lacksReply ? TurnOutcome(turnID: turn.id, kind: .noReply, date: date) : nil
    }

    private static func steerDelivery(_ status: ConversationState.Submission.Status?,
                                      turnIsActive: Bool) -> ChatMessage.Delivery {
        switch status {
        case .failed: .notSent
        case .submitting, .accepted: turnIsActive ? .pendingSteer : .unconfirmed
        case .queued, .uncertain, .confirmed, nil: .unconfirmed
        }
    }

    private static func sendDelivery(_ status: ConversationState.Submission.Status) -> ChatMessage.Delivery? {
        switch status {
        case .submitting: .sending
        case .uncertain: .unconfirmed
        case .failed: .notSent
        case .accepted, .queued, .confirmed: nil
        }
    }

    private static func queueDelivery(_ status: ConversationState.Submission.Status) -> ChatMessage.Delivery? {
        switch status {
        case .submitting: .queueing
        case .queued: .queued
        case .uncertain: .unconfirmed
        case .failed: .notSent
        case .accepted, .confirmed: nil
        }
    }

    /// Visible ids in display order. Unknown local/legacy observations retain
    /// their slots; source positions order every known record, even while a
    /// submission is waiting for canonical acknowledgement.
    private static func orderedVisibleIDs(in turn: ConversationState.Turn, state: ConversationState) -> [String] {
        var ids = state.visibleItems(in: turn).filter { turn.items[$0] != nil }
        let positionedSlots = ids.indices.filter { turn.items[ids[$0]]?.position != nil }
        let positioned = positionedSlots.map { ids[$0] }.sorted {
            let left = turn.items[$0]?.position ?? 0, right = turn.items[$1]?.position ?? 0
            return left == right ? $0 < $1 : left < right
        }
        for (slot, id) in zip(positionedSlots, positioned) { ids[slot] = id }
        return ids
    }

    private static func userContent(_ content: [CodexAppServerV2.UserInput], id: String, parsesVoice: Bool,
                                    cache: inout [String: Memo.UserContent]) -> Memo.UserContent {
        if let cached = cache[id], cached.source == content, cached.parsesVoice == parsesVoice { return cached }
        var attachments: [MessageAttachment] = []
        var voiceMessages: [RealtimeVoiceMessagePresentation] = []
        let parts = content.enumerated().compactMap { index, input -> String? in
            switch input {
            case .text(let value, _):
                if parsesVoice, let voice = RealtimeVoiceMessagePresentation.parse(value) {
                    voiceMessages.append(voice)
                    switch voice {
                    case .request(let input, _): return input
                    case .transcriptTail: return nil
                    }
                }
                return value
            case .dictation(let text, _): return text
            case .image(let reference):
                attachments.append(MessageAttachment(id: ChatMessage.deterministicID(for: "\(id)|image:\(index)"), content: .image(reference)))
                return nil
            case .localImage(let path):
                attachments.append(MessageAttachment(id: ChatMessage.deterministicID(for: "\(id)|image:\(index)"), content: .localImage(path: path)))
                return nil
            case .skill(let name, let path), .mention(let name, let path): return "@\(name) (\(path))"
            }
        }
        let hasDictation = content.contains { if case .dictation = $0 { true } else { false } }
        let prepared = UserMessageText(parts.joined(separator: hasDictation ? "" : "\n\n"))
        var text = prepared.body
        attachments += prepared.filePaths.map {
            MessageAttachment(id: ChatMessage.deterministicID(for: "file:\($0)"), content: .fileReference(path: $0))
        }
        attachments.insert(contentsOf: prepared.pasted.map { MessageAttachment(id: $0.id, content: .text($0.text)) }, at: 0)
        var replies: [QuestionReply]?
        if let entries = QuestionReplyEnvelope.parse(text), !entries.isEmpty {
            replies = entries.map(\.reply)
            text = QuestionReply.displayText(entries.map(\.reply))
        }
        let result = Memo.UserContent(source: content, parsesVoice: parsesVoice, text: text, attachments: attachments,
            inline: prepared.inline.map(InlineMessageContent.init), replies: replies, visualContexts: prepared.visualContexts,
            voiceMessages: voiceMessages)
        cache[id] = result
        return result
    }

    private static func message(_ record: ConversationState.Item, threadID: String, turnID: String,
                                wasSteered: Bool, userContents: inout [String: Memo.UserContent]) -> ChatMessage? {
        let role: ChatMessage.Role
        let text: String
        let clientID: UUID?
        let attachments: [MessageAttachment]
        let questionReplies: [QuestionReply]?
        let visualContexts: [VisualContext]
        let inline: InlineMessageContent?
        var document: ProjectedInput.Document?
        var playbackIDs: [String]?
        let dictationDelivery: [DictationDelivery]?
        switch record.value {
        case .userMessage(_, let content, let clientId, let merged, let delivery, let projection):
            if delivery?.isEmpty == false {
                var seen = Set<String>()
                let ids = ((merged ?? []) + [clientId].compactMap { $0 }).filter {
                    seen.insert(UUID(uuidString: $0)?.uuidString ?? $0).inserted
                }
                if !ids.isEmpty { playbackIDs = ids }
            }
            let ordinals = record.localMessage?.dictationOrdinals ?? []
            let canonical = (delivery ?? []).map { item in
                let ordinal = ordinals.indices.contains(item.ordinal) ? ordinals[item.ordinal] : item.ordinal
                return DictationDelivery(ordinal: ordinal, mode: item.mode, reason: item.reason)
            }
            dictationDelivery = (record.localMessage?.dictationDelivery ?? []) + canonical
            role = .user
            clientID = clientId.flatMap(UUID.init(uuidString:))
            if case .document(let input) = projection, case .text(let original, _) = content.first,
               record.localMessage?.attachments.isEmpty != false, record.localMessage?.inlineContent == nil {
                document = input
                text = original
                attachments = []
                inline = nil
                questionReplies = nil
                visualContexts = []
            } else if let local = record.localMessage, !local.text.isEmpty || !local.attachments.isEmpty {
                text = local.text
                let needsCanonicalImages = local.attachments.contains { if case .canonicalImage = $0.content { true } else { false } }
                let canonical = needsCanonicalImages ? userContent(content, id: record.value.id, parsesVoice: false, cache: &userContents).attachments.filter {
                    switch $0.content { case .image, .localImage: true; default: false }
                } : []
                attachments = local.attachments.map { attachment in
                    guard case .canonicalImage(let index) = attachment.content else { return attachment }
                    return MessageAttachment(id: attachment.id, content: canonical.indices.contains(index)
                        ? canonical[index].content : .unavailableImage)
                }
                inline = local.inlineContent
                questionReplies = local.questionReplies
                visualContexts = local.visualContexts
            } else {
                let prepared = userContent(content, id: record.value.id, parsesVoice: record.localMessage == nil && clientId == nil,
                                           cache: &userContents)
                text = prepared.text
                attachments = prepared.attachments
                inline = prepared.inline
                questionReplies = prepared.replies
                visualContexts = prepared.visualContexts
            }
        case .agentMessage(_, let value, _, _, _):
            role = .codex
            dictationDelivery = nil
            text = value
            clientID = nil
            attachments = []
            inline = nil
            questionReplies = nil
            visualContexts = []
        default: return nil
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return nil }
        let roleKey = role == .user ? "user" : "assistant"
        let id = record.localMessage?.id ?? clientID ?? ChatMessage.deterministicID(
            for: "thread:\(threadID)|turn:\(GatewayNotificationRouting.normalizeTurnID(turnID))|item:\(record.value.id)|role:\(roleKey)")
        var message = ChatMessage(id: id, role: role, text: text, attachments: attachments, inlineContent: inline,
                           date: record.localMessage?.date ?? record.date ?? .distantPast,
                           wasSteered: role == .user && (record.locallySteered ?? record.localMessage?.wasSteered ?? wasSteered),
                           canonicalTurnID: ConversationState.isLocalTurnID(turnID) ? nil : turnID,
                           canonicalItemID: record.completed ? record.value.id : nil,
                           questionReplies: questionReplies,
                           visualContexts: visualContexts,
                           dictationDelivery: dictationDelivery?.isEmpty == false ? dictationDelivery : nil,
                           dictationClientIDs: playbackIDs,
                           isStreaming: role == .codex && !record.completed)
        message.inputDocument = document
        return message
    }
}
