import Foundation
import Testing

@testable import RemoteCoderCore

struct AntigravityStatusTests {
    @Test func decodesOnlyKnownFeatures() throws {
        let decoder = JSONDecoder()
        let current = try decoder.decode(AntigravityStatus.self, from: Data(#"{"enabled":true,"features":["fork","future","queue"]}"#.utf8))
        let legacy = try decoder.decode(AntigravityStatus.self, from: Data(#"{"enabled":true}"#.utf8))
        #expect(current.features == [.fork, .queue])
        #expect(legacy.features.isEmpty)
    }

    private func decode(_ json: String) throws -> AntigravityStatus {
        try JSONDecoder().decode(AntigravityStatus.self, from: Data(json.utf8))
    }

    @Test func aReadyHostReportsItsPlanAndModel() throws {
        let status = try decode(#"{"enabled":true,"status":"ok","plan":"Google AI Pro","modelAvailable":true,"error":null}"#)
        #expect(status.enabled)
        #expect(status.health == .ready)
        #expect(status.plan == "Google AI Pro")
        #expect(status.modelAvailable == true)
        #expect(status.steersRunningTurns == nil)
        #expect(try decode(#"{"enabled":true,"steersRunningTurns":true}"#).steersRunningTurns == true)
    }

    @Test func aSetupFailureKeepsItsReasonAndLeavesThePlanUnknown() throws {
        let status = try decode(#"{"enabled":true,"status":"unavailable","plan":null,"modelAvailable":null,"error":"agy is missing"}"#)
        #expect(status.health == .unavailable)
        #expect(status.plan == nil)
        #expect(status.modelAvailable == nil)
        #expect(status.error == "agy is missing")
    }

    @Test func aHostWithoutAntigravityDecodesAsDisabled() throws {
        let status = try decode(#"{"enabled":false}"#)
        #expect(!status.enabled)
        #expect(status.health == .unknown)
    }

    static let healthWithQuota = #"""
    {"enabled":true,"status":"ok","plan":"Google AI Pro","modelAvailable":true,"error":null,"credits":{"remainingCredits":0,"observedAt":1796052600},"quota":{"windows":[
     {"id":"gemini-weekly","label":"Weekly","durationMinutes":10080,"usedPercent":1.7162799835205078,"resetsAt":1796594119.0,"model":null,"observedAt":1796052600.0},
     {"id":"gemini-5h","label":"5-hour","durationMinutes":300,"usedPercent":0.0,"resetsAt":null,"model":null,"observedAt":1796052600.0}],
     "error":null,"revision":1}}
    """#

    @Test func quotaKeepsAnOldGatewayDistinctFromAnUncheckedOrFailedRead() throws {
        #expect(try decode(#"{"enabled":true,"status":"ok"}"#).quota == nil)
        let unchecked = try decode(#"{"enabled":true,"status":"ok","quota":{"windows":null,"error":null,"revision":0}}"#)
        #expect(unchecked.quota == AntigravityStatus.Quota(windows: nil, error: nil, revision: 0))
        #expect(unchecked.usageRows(now: .now, isStale: false).isEmpty)

        let read = try decode(Self.healthWithQuota)
        let now = Date(timeIntervalSince1970: 1_796_052_700)
        #expect(read.quota?.observedAt == 1_796_052_600)
        #expect(read.resetDates == [Date(timeIntervalSince1970: 1_796_594_119)])
        let rows = read.usageRows(now: now, isStale: false)
        #expect(rows.map(\.kind) == [.weekly, .fiveHour])
        #expect(rows.map(\.remainingPercent) == [98, 100])
        #expect(rows.allSatisfy { !$0.isStale })
        #expect(read.usageRows(now: now, isStale: true).allSatisfy { $0.isStale })

        let failed = try decode(Self.healthWithQuota.failed(revision: 2))
        #expect(failed.quota?.error == "agy timed out")
        #expect(failed.usageRows(now: now, isStale: false).allSatisfy { $0.isStale })
    }

    @Test func aStaleReplyNeverOverwritesANewerPush() throws {
        let firstRead = try decode(Self.healthWithQuota)
        let failedPush = try decode(Self.healthWithQuota.failed(revision: 2))
        let replyBeforeTheFailure = firstRead
        #expect(failedPush.replaces(firstRead))
        #expect(!replyBeforeTheFailure.replaces(failedPush))

        let replyBeforeTheFirstRead = try decode(#"{"enabled":true,"status":"ok","quota":{"windows":null,"error":null,"revision":0}}"#)
        #expect(firstRead.replaces(replyBeforeTheFirstRead))
        #expect(!replyBeforeTheFirstRead.replaces(firstRead))

        let unavailable = try decode(Self.healthWithQuota.replacingOccurrences(of: #""status":"ok""#, with: #""status":"unavailable""#))
        #expect(unavailable.replaces(firstRead))
        #expect(!firstRead.replaces(firstRead))
        #expect(firstRead.replaces(nil))
    }

    @Test func aPassedResetShowsTheWindowFull() {
        let window = AccountUsageWindow(id: "gemini-5h", label: "5-hour", durationMinutes: 300, usedPercent: 40,
                                        resetsAt: 1000, model: nil, observedAt: 500)
        #expect(window.settled(at: Date(timeIntervalSince1970: 999)) == window)
        let settled = window.settled(at: Date(timeIntervalSince1970: 1000))
        #expect(settled.usedPercent == 0)
        #expect(settled.resetsAt == nil)
        #expect(settled.observedAt == 500)
        let row = settled.usageRow(id: "row", isStale: false, warningObservedAt: Date(timeIntervalSince1970: 500),
                                   now: Date(timeIntervalSince1970: 1000))
        #expect(row.remainingPercent == 100)
        #expect(row.resetText == nil)
        #expect(row.runOutWarning == nil)
    }

    @Test func anUnprobedOrUnrecognizedStatusStaysUnknown() throws {
        #expect(try decode(#"{"enabled":true,"status":"unknown"}"#).health == .unknown)
        #expect(try decode(#"{"enabled":true,"status":"degraded"}"#).health == .unknown)
    }
}

private extension String {
    func failed(revision: Int) -> String {
        replacingOccurrences(of: #""error":null,"revision":1}}"#, with: #""error":"agy timed out","revision":\#(revision)}}"#)
    }
}
