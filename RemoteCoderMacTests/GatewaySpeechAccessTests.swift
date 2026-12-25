import Foundation
import SpeechKit
import Testing
@testable import RemoteCoder

struct GatewaySpeechAccessTests {
    private let host = GatewayHostConfiguration(id: UUID(), name: "Test", hostname: "offline.invalid", port: 443, authToken: "gateway-secret")

    @Test(arguments: [([401], 2, "dictation-key-2"), ([401, 401], 2, nil), ([403], 1, nil)] as [([Int], Int, String?)])
    func onlyTheFirstUnauthorizedResponseFetchesANewKeyAndRetries(failures: [Int], attempts: Int, key: String?) async throws {
        let remote = DictationAccessSource()
        let attempt = DictationAccessAttempt()
        let accepted = try? await access(remote: remote).perform { providerAccess in
            guard case .router(let router) = providerAccess else { throw URLError(.badURL) }
            let index = await attempt.next() - 1
            if failures.indices.contains(index) { throw SpeechKitError.httpFailure(statusCode: failures[index], body: "") }
            return router.key
        }
        #expect(accepted == key)
        #expect(await attempt.count == attempts)
        #expect(await remote.count == attempts)
    }

    @Test func webSocketAuthenticationRefusalRefreshesTheCredentialForSavedAudio() async throws {
        let remote = DictationAccessSource()
        let access = access(remote: remote)
        _ = try await access.access(to: .elevenLabs)
        try await access.refreshIfUnauthorized(RealtimeDictationError.connectionFailed(SpeechKitError.webSocketHandshakeFailed(statusCode: 401)))
        #expect(await remote.count == 2)
    }

    private func access(remote: DictationAccessSource) -> GatewaySpeechAccess {
        GatewaySpeechAccess(host: host, credentials: GatewayDictationCredentials(host: host,
            storage: MemoryGatewayCredentials(), fetch: { try await remote.fetch() }))
    }
}

private actor DictationAccessSource {
    private(set) var count = 0
    func fetch() throws -> DictationRouterCredential {
        count += 1
        guard let origin = URL(string: "https://dictation.example") else { throw URLError(.badURL) }
        return try DictationRouterCredential(origin: origin, key: "dictation-key-\(count)")
    }
}

private actor DictationAccessAttempt {
    private(set) var count = 0
    func next() -> Int { count += 1; return count }
}
