import Foundation
import Testing
@testable import RemoteCoderCore

@MainActor
struct ConversationSubscriptionTests {
    @Test(.timeLimit(.minutes(1))) func malformedCheckpointClosesTheRegistrationBeforeFailing() async throws {
        let server = try FakeGatewayServer()
        let url = try await server.startURL()
        let gateway = GatewayClient(config: .init(url: url, authToken: "test", hostLabel: "test"), routes: nil)
        let request = Task { try await gateway.subscribe(threadID: "thread") }
        await server.waitForSubscribe()
        try await server.releaseSubscribe(malformed: true)
        #expect(await server.waitForClose() == "observer-1")
        do { _ = try await request.value; Issue.record("Malformed checkpoint was accepted") }
        catch is DecodingError {} catch { Issue.record(error) }
        await gateway.disconnect()
        await server.stop()
    }

    @Test(.timeLimit(.minutes(1))) func timedOutSubscribeClosesItsLateRegistration() async throws {
        let server = try FakeGatewayServer()
        let url = try await server.startURL()
        let gateway = GatewayClient(config: .init(url: url, authToken: "test", hostLabel: "test"), routes: nil,
            timeouts: .init(history: .milliseconds(300)))
        let request = Task { try await gateway.subscribe(threadID: "thread") }
        await server.waitForSubscribe()
        do { _ = try await request.value; Issue.record("Expected the bounded subscribe timeout") }
        catch GatewayClient.ClientError.requestTimedOut(let method) { #expect(method == "thread/subscribe") }
        catch { Issue.record(error) }
        try await server.releaseSubscribe(malformed: false)
        #expect(await server.waitForClose() == "observer-1")
        #expect(await gateway.isConnected)
        await gateway.disconnect()
        await server.stop()
    }
}
