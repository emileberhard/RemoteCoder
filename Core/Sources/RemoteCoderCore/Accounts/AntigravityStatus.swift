import Foundation

struct AntigravityCredits: Decodable, Equatable, Sendable {
    let remainingCredits: Double
    let observedAt: Double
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
    let credits: AntigravityCredits?
    private let status: String?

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
