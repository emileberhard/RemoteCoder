import Foundation

/// Polls a main-actor condition instead of sleeping a fixed amount. The limit only stops a hang.
@MainActor
func waitUntil(
    timeout: Duration = .seconds(30),
    _ condition: @MainActor () async throws -> Bool
) async rethrows -> Bool {
    let interval = Duration.milliseconds(10)
    for _ in 0..<Int(timeout / interval) {
        if try await condition() { return true }
        try? await Task.sleep(for: interval)
    }
    return try await condition()
}
