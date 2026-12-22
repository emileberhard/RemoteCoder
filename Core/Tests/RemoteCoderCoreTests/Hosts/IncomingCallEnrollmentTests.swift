import Foundation
import Testing
@testable import RemoteCoderCore

@MainActor
struct IncomingCallEnrollmentTests {
    @Test func enrollmentPreservesIdentityAcrossRenamesAndRejectsSilentReplacement() async throws {
        let hostID = UUID()
        let callID = UUID()
        var host = GatewayHostConfiguration(
            id: hostID, name: "Original", hostname: "original.invalid", port: 1234, authToken: "test"
        )
        let settings = HostStore(hosts: [host], activeHostID: hostID, defaults: InMemoryDefaults(), credentials: MemoryGatewayCredentials())
        try settings.enrollIncomingCalls(host: host, serverHostID: callID)
        host.name = "Renamed"
        settings.upsert(host)
        #expect(settings.hosts[0].incomingCallHostID == callID)
        #expect(throws: AgentIncomingCallError.self) {
            try settings.enrollIncomingCalls(host: host, serverHostID: hostID)
        }
        #expect(settings.hosts[0].incomingCallHostID == callID)
        host.hostname = "replacement.invalid"
        settings.upsert(host)
        #expect(settings.hosts[0].incomingCallHostID == nil)
    }
}
