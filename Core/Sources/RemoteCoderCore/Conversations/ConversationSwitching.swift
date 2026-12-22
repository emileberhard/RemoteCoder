import Foundation
import Observation

struct ConversationSwitchHeader: Codable, Equatable, Sendable {
    enum ObservationMode: String, Codable, Sendable {
        case gateway, native
    }

    enum Action: String, Codable, Sendable, CaseIterable {
        case switchModel = "switch"
        case start, steer, interrupt, queue, fork, compact, voice, rename, changes
    }

    struct Selection: Codable, Equatable, Sendable {
        let provider: AgentProvider
        let model: String
        var effort: String?
        var route: String?
        var serviceTier: String?
        var summary: String?

        private enum CodingKeys: String, CodingKey { case provider, model, effort, route, serviceTier, summary }

        init(provider: AgentProvider, model: String, effort: String?, route: String?, serviceTier: String?,
             summary: String?) {
            self.provider = provider
            self.model = model
            self.effort = effort
            self.route = route
            self.serviceTier = serviceTier
            self.summary = summary
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            provider = try values.decode(AgentProvider.self, forKey: .provider)
            model = try values.decode(String.self, forKey: .model)
            effort = try values.decodeIfPresent(String.self, forKey: .effort)
            route = try values.decodeIfPresent(String.self, forKey: .route)
            serviceTier = try values.decodeIfPresent(String.self, forKey: .serviceTier)
            summary = try values.decodeIfPresent(String.self, forKey: .summary)
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(provider, forKey: .provider)
            try values.encode(model, forKey: .model)
            try values.encode(effort, forKey: .effort)
            try values.encode(route, forKey: .route)
            try values.encode(serviceTier, forKey: .serviceTier)
            try values.encode(summary, forKey: .summary)
        }

        var speed: ConversationSpeed? { CodexAppServerV2.ServiceTier.speedSelection(for: serviceTier) }
    }

    struct Execution: Codable, Equatable, Sendable {
        let turnId: String
        let provider: AgentProvider
        let model: String?
        let effort: String?
    }

    struct InputHold: Codable, Equatable, Sendable {
        let message: String
    }

    let threadId: String
    let cwd: String?
    let revision: UInt64
    let selection: Selection
    let observationMode: ObservationMode
    let switched: Bool
    let actions: Set<Action>
    let active: Execution?
    let switchDisabledReason: String?
    let inputHold: InputHold?

    private enum CodingKeys: String, CodingKey {
        case threadId, cwd, revision, selection, observationMode, switched, actions, active, switchDisabledReason, inputHold
    }

    init(threadId: String, cwd: String?, revision: UInt64, selection: Selection, observationMode: ObservationMode,
         switched: Bool, actions: Set<Action>, active: Execution?, switchDisabledReason: String?, inputHold: InputHold?) {
        self.threadId = threadId
        self.cwd = cwd
        self.revision = revision
        self.selection = selection
        self.observationMode = observationMode
        self.switched = switched
        self.actions = actions
        self.active = active
        self.switchDisabledReason = switchDisabledReason
        self.inputHold = inputHold
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        threadId = try values.decode(String.self, forKey: .threadId)
        guard !threadId.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .threadId, in: values, debugDescription: "Empty chat id")
        }
        cwd = try values.decodeIfPresent(String.self, forKey: .cwd)
        revision = try values.decode(UInt64.self, forKey: .revision)
        selection = try values.decode(Selection.self, forKey: .selection)
        observationMode = try values.decode(ObservationMode.self, forKey: .observationMode)
        switched = try values.decodeIfPresent(Bool.self, forKey: .switched) ?? false
        actions = Set(try values.decodeIfPresent([String].self, forKey: .actions)?.compactMap(Action.init(rawValue:)) ?? [])
        active = try values.decodeIfPresent(Execution.self, forKey: .active)
        switchDisabledReason = try values.decodeIfPresent(String.self, forKey: .switchDisabledReason)
        inputHold = try? values.decodeIfPresent(InputHold.self, forKey: .inputHold)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(threadId, forKey: .threadId)
        try values.encodeIfPresent(cwd, forKey: .cwd)
        try values.encode(revision, forKey: .revision)
        try values.encode(selection, forKey: .selection)
        try values.encode(observationMode, forKey: .observationMode)
        try values.encode(switched, forKey: .switched)
        try values.encode(actions.map(\.rawValue).sorted(), forKey: .actions)
        try values.encodeIfPresent(active, forKey: .active)
        try values.encodeIfPresent(switchDisabledReason, forKey: .switchDisabledReason)
        try values.encodeIfPresent(inputHold, forKey: .inputHold)
    }

    var allowsSwitching: Bool { actions.contains(.switchModel) && switchDisabledReason == nil }

    func allows(_ action: Action) -> Bool? {
        guard actions.contains(action) else { return false }
        return switched ? true : nil
    }

    static let actionUnavailable = "Not available in this chat."

    var coverageHarnesses: Set<AgentProvider> { Set([selection.provider] + (active.map { [$0.provider] } ?? [])) }

    var distinctActiveExecution: Execution? {
        guard let active, active.provider != selection.provider || active.model.map({ $0 != selection.model }) == true
            || active.effort.flatMap({ running in selection.effort.map { running != $0 } }) == true
        else { return nil }
        return active
    }
}

struct TurnSwitch: Codable, Equatable, Sendable {
    enum Coverage: String, Codable, Sendable {
        case native, complete, partial, unavailable
    }

    let provider: AgentProvider
    let model: String
    let revision: UInt64
    let coverage: Coverage
}

@MainActor @Observable
final class ConversationSwitchDirectory {
    static let capacity = 1_024

    private(set) var headers: [String: ConversationSwitchHeader] = [:]
    @ObservationIgnored private var recency: [String] = []

    @discardableResult
    func accept(_ header: ConversationSwitchHeader, authoritative: Bool) -> Bool {
        if let current = headers[header.threadId] {
            let newer = authoritative ? header.revision >= current.revision : header.revision > current.revision
            guard newer, header != current else { return false }
        }
        headers[header.threadId] = header
        recency.removeAll { $0 == header.threadId }
        recency.append(header.threadId)
        while recency.count > Self.capacity { headers.removeValue(forKey: recency.removeFirst()) }
        return true
    }

    func header(for threadID: String) -> ConversationSwitchHeader? { headers[threadID] }

    func forget(threadID: String) {
        guard headers.removeValue(forKey: threadID) != nil else { return }
        recency.removeAll { $0 == threadID }
    }

    func switchedHeader(for threadID: String) -> ConversationSwitchHeader? {
        headers[threadID].flatMap { $0.switched ? $0 : nil }
    }

    func forksAtTurnBoundaries(threadID: String) -> Bool {
        if let header = switchedHeader(for: threadID) { return header.actions.contains(.fork) }
        return AgentProvider.provider(forThreadID: threadID).forksAtTurnBoundaries
    }

    func nextProvider(threadID: String) -> AgentProvider {
        headers[threadID]?.selection.provider ?? AgentProvider.provider(forThreadID: threadID)
    }

    func replaysFromGatewayHistory(threadID: String) -> Bool {
        if let header = headers[threadID] { return header.observationMode == .gateway }
        return AgentProvider.provider(forThreadID: threadID).replaysFromGatewayHistory
    }

    func coverageHarnesses(threadID: String) -> Set<AgentProvider> {
        guard let header = switchedHeader(for: threadID) else { return [AgentProvider.provider(forThreadID: threadID)] }
        return header.coverageHarnesses
    }

    var switchedCoverageHarnesses: [String: Set<AgentProvider>] {
        Dictionary(uniqueKeysWithValues: headers.values.lazy.filter(\.switched).map { ($0.threadId, $0.coverageHarnesses) })
    }

    var switchedThreads: Set<String> { Set(headers.values.lazy.filter(\.switched).map(\.threadId)) }

    var observationModes: [String: ConversationSwitchHeader.ObservationMode] {
        headers.mapValues(\.observationMode)
    }
}

extension ConversationSwitchHeader.Selection {
    init(_ settings: ConversationSettingsUpdate, model: ModelOption, replacing current: Self) {
        let serviceTier: String? = switch settings.serviceTier {
        case .set(let tier): tier.rawValue
        case .clear: nil
        case nil: current.serviceTier
        }
        self.init(provider: model.provider, model: model.id, effort: settings.effort, route: model.modelProvider?.id,
                  serviceTier: serviceTier, summary: model.provider == current.provider ? current.summary : nil)
    }

    func answersLike(_ other: Self) -> Bool {
        provider == other.provider && model == other.model && effort == other.effort && serviceTier == other.serviceTier
    }
}

struct ConversationSelectionSave: Encodable, Sendable, Equatable {
    let threadId: String
    let requestId: String
    var expectedRevision: UInt64
    let selection: ConversationSwitchHeader.Selection
}

struct ConversationSelectionSaveResult: Decodable, Sendable {
    enum Status: String, Decodable, Sendable { case saved, conflict }
    let status: Status
    let conversation: ConversationSwitchHeader
}

struct ConversationInputSubmission: Encodable, Sendable {
    enum WhenActive: String, Encodable, Sendable { case queue, skip, steer }

    let threadId: String
    let inputId: String
    let input: [CodexAppServerV2.UserInput]
    let ifActive: WhenActive
    let expectedRevision: UInt64?
    let expectedTurnId: String?
    let additionalContext: [String: CodexAppServerV2.AdditionalContextEntry]?
    let cyberAccessProgram: CodexAppServerV2.CyberAccessProgram?

    private enum CodingKeys: String, CodingKey {
        case threadId, inputId, input, ifActive, expectedRevision, expectedTurnId, additionalContext, cyberAccessProgram
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(threadId, forKey: .threadId)
        try values.encode(inputId, forKey: .inputId)
        try values.encode(input, forKey: .input)
        try values.encode(ifActive, forKey: .ifActive)
        try values.encodeIfPresent(expectedRevision, forKey: .expectedRevision)
        try values.encodeIfPresent(expectedTurnId, forKey: .expectedTurnId)
        try values.encodeIfPresent(additionalContext, forKey: .additionalContext)
        try values.encodeIfPresent(cyberAccessProgram, forKey: .cyberAccessProgram)
    }
}

struct ConversationInputReceipt: Decodable, Sendable, Equatable {
    enum Disposition: Sendable, Equatable {
        case wait, claimed, sending, unknown, accepted, recovering, delivered
        case skipped, blocked, conflict, notStarted, missing
        case unrecognized(String)

        init(_ raw: String) {
            self = switch raw {
            case "wait": .wait
            case "claimed": .claimed
            case "sending": .sending
            case "unknown": .unknown
            case "accepted": .accepted
            case "recovering": .recovering
            case "delivered": .delivered
            case "skipped": .skipped
            case "blocked": .blocked
            case "conflict": .conflict
            case "notStarted": .notStarted
            case "missing": .missing
            default: .unrecognized(raw)
            }
        }
    }

    enum Mode: String, Decodable, Sendable { case start, steer }

    let threadId: String
    let inputId: String
    let disposition: Disposition
    let attempt: Int?
    let revision: UInt64?
    let turnId: String?
    let provider: AgentProvider?
    let mode: Mode?
    let reason: String?
    let message: String?

    private enum CodingKeys: String, CodingKey {
        case threadId, inputId, disposition, attempt, revision, turnId, provider, mode, reason, message
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        threadId = try values.decode(String.self, forKey: .threadId)
        inputId = try values.decode(String.self, forKey: .inputId)
        disposition = Disposition(try values.decode(String.self, forKey: .disposition))
        attempt = try values.decodeIfPresent(Int.self, forKey: .attempt)
        revision = try values.decodeIfPresent(UInt64.self, forKey: .revision)
        turnId = try values.decodeIfPresent(String.self, forKey: .turnId)
        provider = try? values.decodeIfPresent(AgentProvider.self, forKey: .provider)
        mode = try? values.decodeIfPresent(Mode.self, forKey: .mode)
        reason = try values.decodeIfPresent(String.self, forKey: .reason)
        let message = try? values.decodeIfPresent(String.self, forKey: .message)
        self.message = message.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }

    enum Outcome: Equatable, Sendable {
        case startedTurn(String)
        case steered(String)
        case pending
        case notSent(String)
        case uncertain(String)
    }

    var steerTargetEnded: Bool {
        switch (disposition, reason) {
        case (.skipped, "turnNotRunning"), (.notStarted, "turnNotRunning"), (.conflict, "turnChanged"):
            return true
        default:
            return false
        }
    }

    var outcome: Outcome {
        switch disposition {
        case .accepted, .recovering:
            guard let turnId, !turnId.isEmpty else { return .uncertain(message ?? "The gateway accepted the message without naming its turn.") }
            return .startedTurn(turnId)
        case .delivered:
            guard let turnId, !turnId.isEmpty else { return .uncertain(message ?? "The gateway delivered the message without naming its turn.") }
            return .steered(turnId)
        case .unknown where reason == "inactiveUnknown":
            return .uncertain(message ?? "The chat stopped before confirming this message.")
        case .unknown where reason == "evidenceUnavailable":
            return .uncertain(message ?? "The gateway can't confirm this message yet, so it's holding later messages.")
        case .claimed, .sending, .unknown:
            return .pending
        case .wait where reason == "evidenceUnavailable":
            return .notSent(message ?? "An earlier message is still unconfirmed, so this one wasn't sent.")
        case .wait where reason == "backgroundWork":
            return .notSent(message ?? "Wait for Claude’s background work to finish before switching.")
        case .wait:
            return .notSent(message ?? "The chat was busy, so this message wasn't sent.")
        case .skipped, .blocked, .conflict, .notStarted:
            return .notSent(message ?? refusal)
        case .missing:
            return .uncertain(message ?? "The gateway has no record of this message yet.")
        case .unrecognized:
            return .uncertain(message ?? "The gateway couldn't confirm whether this message was sent.")
        }
    }

    private var refusal: String {
        switch reason {
        case "busy"?: "The chat was busy, so this message wasn't sent."
        case "revisionChanged"?: "The chat's model changed, so this message wasn't sent."
        case "turnChanged"?, "turnNotRunning"?: "The reply you were guiding ended, so this message wasn't sent."
        case "gatewayRestartedBeforeSend"?: "The gateway restarted before sending this message."
        default: "The gateway didn't send this message."
        }
    }
}
