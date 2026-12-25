import Foundation
import Testing
@testable import RemoteCoderCore

struct HistoryRefreshTimingTests {
    @Test(arguments: [(0, 15), (-12, 3), (nil, 15), (-60, 15), (-15, 15), (3_600, 15)] as [(TimeInterval?, Int)])
    func theNextCheckWaitsUntilTheHistoryIsFifteenSecondsOld(lastRefresh: TimeInterval?, seconds: Int) {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(HistoryRefreshTiming.delay(after: lastRefresh.map(now.addingTimeInterval), now: now) == .seconds(seconds))
    }
}
