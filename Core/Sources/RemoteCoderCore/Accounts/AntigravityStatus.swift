import Foundation

struct AntigravityStatus: Decodable, Equatable, Sendable {
    enum Health: Equatable, Sendable {
        case ready
        case unavailable
        case unknown
    }

    struct Quota: Decodable, Equatable, Sendable {
        let windows: [AccountUsageWindow]?
        let error: String?

        var observedAt: Double? { windows?.compactMap(\.observedAt).max() }
    }

    let enabled: Bool
    let plan: String?
    let modelAvailable: Bool?
    let error: String?
    let quota: Quota?
    private let status: String?

    var health: Health {
        switch status {
        case "ok": .ready
        case "unavailable": .unavailable
        default: .unknown
        }
    }

    var resetDates: [Date] { (quota?.windows ?? []).compactMap(\.resetDate).sorted() }

    func usageRows(now: Date) -> [CodexUsageLimitRow] {
        guard let quota, let windows = quota.windows else { return [] }
        return windows.map { window in
            window.settled(at: now).usageRow(id: window.id, isStale: quota.error != nil,
                warningObservedAt: window.observedAt.map(Date.init(timeIntervalSince1970:)), now: now)
        }
    }
}
