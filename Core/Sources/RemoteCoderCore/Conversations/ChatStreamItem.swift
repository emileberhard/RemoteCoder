import Foundation

enum ChatStreamItem: Identifiable, Sendable, Equatable {
    case message(ChatMessage)
    case agentInput(AgentInputRow)
    case question(QuestionPrompt)
    case timeline(JobTimeline)
    case activity(JobTimelineEvent)
    case historyEdge(HistoryEdge)
    case turnOutcome(TurnOutcome)
    case replyEdits(ReplyEdits)
    case viewedImages(id: String, images: [ViewedMedia])
    case viewedDocument(ViewedMedia)
    case visual(VisualRow)
    case compaction(CompactionMarker)
    case harnessSwitch(HarnessSwitchMarker)

    static func questionRowID(itemID: String) -> String { "question-\(itemID)" }
    static func activityRowID(eventID: String) -> String { "activity-\(eventID)" }

    var actionTarget: MessageActionTarget? {
        switch self {
        case .visual(let visual): return visual.reply
        case .message(let message):
            guard !message.isStreaming, message.delivery == nil || message.delivery == .steered else { return nil }
            switch message.visualReplyPart {
            case .interior: return nil
            case .last(let reply): return reply
            case nil: return MessageActionTarget(message: message, fragmentIDs: [])
            }
        default: return nil
        }
    }

    var id: String {
        switch self {
        case .historyEdge(let edge): return edge.id
        case .agentInput(let row): return row.id
        case .message(let message):
            return "message-\(message.id.uuidString)"
        case .question(let prompt):
            return Self.questionRowID(itemID: prompt.itemID)
        case .timeline(let timeline):
            return "timeline-\(timeline.id)"
        case .activity(let event):
            return Self.activityRowID(eventID: event.id)
        case .replyEdits(let edits): return "edits-\(edits.turnID)"
        case .turnOutcome(let outcome):
            return "outcome-\(outcome.turnID)"
        case .viewedImages(let id, _): return id
        case .viewedDocument(let media):
            return media.rowID
        case .visual(let visual):
            return visual.rowID
        case .compaction(let marker):
            return marker.id
        case .harnessSwitch(let marker):
            return marker.id
        }
    }
}

struct HarnessSwitchMarker: Sendable, Equatable {
    let turnID: String
    let change: TurnSwitch

    var id: String { "harness-switch-\(turnID)" }
}

/// Canonical markers keep their position and identity through completion and history reads.
struct CompactionMarker: Sendable, Equatable {
    let id: String
    var compaction: ConversationCompaction
}

struct ViewedMedia: Sendable, Equatable {
    let itemID: String
    let index: Int
    let path: String
    let caption: String

    var rowID: String { "viewed-media-\(itemID)-\(index)" }
}

struct TurnOutcome: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case failed(message: String?)
        case noReply
    }

    let turnID: String
    let kind: Kind
    let date: Date
}

extension [ChatStreamItem] {
    func differsOnlyInStreamingText(from previous: [ChatStreamItem]) -> Bool {
        count == previous.count && zip(previous, self).allSatisfy { old, new in
            guard case .message(var shown) = old, case .message(let next) = new, shown.isStreaming, next.isStreaming else {
                return old == new
            }
            shown.text = next.text
            return shown == next
        }
    }

    func continues(_ previous: [ChatStreamItem]) -> Bool {
        let shared = Swift.max(1, Swift.max(previous.count, count) - Self.liveStep)
        guard previous.count >= shared, count >= shared else { return false }
        return (0..<shared).allSatisfy { self[$0].id == previous[$0].id }
    }

    private static var liveStep: Int { 3 }

    var endsAtNewerHistoryEdge: Bool {
        if case .historyEdge(let edge) = last { edge.kind == .newer } else { false }
    }
}
