import Foundation

struct SubscriptionUsage: Identifiable {
    let id: String
    let title: String
    let rows: [CodexUsageLimitRow]
    let verified: Bool
    let marks: [String]
    let unavailable: String?
    let availableAt: Double?
    let resets: AccountResets?
    let notice: String?
    let resetsStale: Bool

    init(_ group: AccountDirectory.AccountGroup, automatic: Bool) {
        id = group.id
        title = group.title
        rows = group.sample.usageRows
        verified = false
        marks = automatic ? ["Automatic"] : []
        unavailable = group.sample.notReadyReason
        availableAt = nil
        resets = group.sample.resets
        notice = group.sample.usageNotice
        resetsStale = group.sample.stale
    }

    init(_ account: ClaudeRouterAccount, marks: [String]) {
        id = "router:\(account.id)"
        title = account.label
        rows = account.usageRows(now: .now)
        verified = account.cyberVerified == true
        self.marks = marks
        unavailable = account.availability == .available ? nil : account.availabilityText
        availableAt = account.availableAt
        resets = account.resets
        notice = account.notice
        resetsStale = account.resets?.isStale(now: .now) != false
    }
}
