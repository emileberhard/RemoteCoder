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
