import Foundation

nonisolated enum PollingFailure: Error { case timedOut }

nonisolated func eventually(_ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    while await !condition() {
        guard ContinuousClock.now < deadline else { throw PollingFailure.timedOut }
        try await Task.sleep(for: .milliseconds(1))
    }
}
