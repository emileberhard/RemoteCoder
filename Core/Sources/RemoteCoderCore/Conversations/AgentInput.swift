import Foundation

struct AgentInput: Codable, Equatable, Sendable {
    enum Kind: String, Codable { case message, notice, completion }
    enum Outcome: String, Codable { case completed, failed, stopped }

    struct Sender: Codable, Equatable, Sendable {
        let hostId: UUID
        let threadId: String
    }

    struct Result: Codable, Equatable, Sendable {
        enum State: String, Codable { case available, unavailable, expired }
        let state: State
        let text: String?
        let truncated: Bool?
        let reason: String?
    }

    let kind: Kind
    let sender: Sender
    let body: String?
    let outcome: Outcome?
    let result: Result?
    let reason: String?
    let effects: String?

    var isComplete: Bool {
        guard !sender.threadId.isEmpty else { return false }
        switch kind {
        case .message, .notice: return body != nil && outcome == nil && result == nil
        case .completion:
            guard let outcome, let result, body == nil else { return false }
            if outcome == .failed, reason == nil { return false }
            if outcome == .stopped, effects != "mayHaveRun", effects != "notStarted" { return false }
            switch result.state {
            case .available: return result.text != nil && result.truncated != nil
            case .unavailable: return result.reason != nil
            case .expired: return true
            }
        }
    }

    var text: String {
        if let body { return body }
        if result?.state == .expired { return "Result expired" }
        return result?.text ?? result?.reason ?? ""
    }

    var status: String? {
        switch kind {
        case .notice: "Pending"
        case .completion: outcome?.rawValue.capitalized
        case .message: nil
        }
    }
}

struct AgentInputRow: Sendable, Equatable {
    let itemID: String
    let threadID: String
    let turnID: String
    let input: AgentInput
    let original: String

    var preview: String {
        String(input.text.drop(while: \.isWhitespace).prefix(while: { !$0.isNewline }).prefix(200))
    }

    var id: String { "agent-input-\(turnID)-\(itemID)" }
}

enum ProjectedInput: Codable, Equatable, Sendable {
    struct Run: Codable, Equatable, Sendable {
        let name: String
        let runId: String
        let summary: String
        let task: String
        let event: String
    }

    struct Field: Codable, Equatable, Sendable {
        let label: String
        let text: String
    }

    enum Document: Equatable, Sendable {
        case automation([Run])
        case xml(root: String, preview: String, fields: [Field])
    }

    case agent(AgentInput)
    case document(Document)

    private enum CodingKeys: CodingKey { case kind, agent, runs, root, preview, fields }
    private enum Kind: String, Codable { case agent, automation, xml }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(Kind.self, forKey: .kind) {
        case .agent:
            let agent = try values.decode(AgentInput.self, forKey: .agent)
            if agent.isComplete { self = .agent(agent); return }
        case .automation:
            let runs = try values.decode([Run].self, forKey: .runs)
            if !runs.isEmpty { self = .document(.automation(runs)); return }
        case .xml:
            let fields = try values.decode([Field].self, forKey: .fields)
            if !fields.isEmpty {
                self = .document(.xml(root: try values.decode(String.self, forKey: .root),
                                      preview: try values.decode(String.self, forKey: .preview), fields: fields))
                return
            }
        }
        throw DecodingError.dataCorruptedError(forKey: .kind, in: values, debugDescription: "Incomplete input presentation")
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .agent(let agent):
            try values.encode(Kind.agent, forKey: .kind)
            try values.encode(agent, forKey: .agent)
        case .document(.automation(let runs)):
            try values.encode(Kind.automation, forKey: .kind)
            try values.encode(runs, forKey: .runs)
        case .document(.xml(let root, let preview, let fields)):
            try values.encode(Kind.xml, forKey: .kind)
            try values.encode(root, forKey: .root)
            try values.encode(preview, forKey: .preview)
            try values.encode(fields, forKey: .fields)
        }
    }
}
