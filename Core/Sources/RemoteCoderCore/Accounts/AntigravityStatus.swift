import Foundation

enum AntigravityFeature: String, Sendable, CaseIterable {
    case titleRegeneration, compaction, fork, changes, queue, voice, agents
}

struct AntigravityStatus: Decodable, Equatable, Sendable {
    enum Health: Equatable, Sendable {
        case ready
        case unavailable
        case unknown
    }

    struct Quota: Decodable, Equatable, Sendable {
        let windows: [AccountUsageWindow]?
        let error: String?
        let revision: UInt64

        var observedAt: Double? { windows?.compactMap(\.observedAt).max() }
    }

    let enabled: Bool
    let steersRunningTurns: Bool?
    let plan: String?
    let modelAvailable: Bool?
    let error: String?
    let quota: Quota?
    private let status: String?

    let features: Set<AntigravityFeature>

    private enum CodingKeys: String, CodingKey {
        case enabled, steersRunningTurns, plan, modelAvailable, error, quota, status, features
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        steersRunningTurns = try values.decodeIfPresent(Bool.self, forKey: .steersRunningTurns)
        plan = try values.decodeIfPresent(String.self, forKey: .plan)
        modelAvailable = try values.decodeIfPresent(Bool.self, forKey: .modelAvailable)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        quota = try values.decodeIfPresent(Quota.self, forKey: .quota)
        status = try values.decodeIfPresent(String.self, forKey: .status)
        let names = try values.decodeIfPresent([String].self, forKey: .features) ?? []
        features = Set(names.compactMap(AntigravityFeature.init(rawValue:)))
    }

    var health: Health {
        switch status {
        case "ok": .ready
        case "unavailable": .unavailable
        default: .unknown
        }
    }

    var resetDates: [Date] { (quota?.windows ?? []).compactMap(\.resetDate).sorted() }

    func usageRows(now: Date, isStale: Bool) -> [CodexUsageLimitRow] {
        guard let quota, let windows = quota.windows else { return [] }
        return windows.map { window in
            window.settled(at: now).usageRow(id: window.id, isStale: isStale || quota.error != nil,
                warningObservedAt: window.observedAt.map(Date.init(timeIntervalSince1970:)), now: now)
        }
    }

    func replaces(_ held: AntigravityStatus?) -> Bool {
        guard let held else { return true }
        guard self != held else { return false }
        guard let incoming = quota?.revision, let current = held.quota?.revision else { return true }
        return incoming >= current
    }
}
