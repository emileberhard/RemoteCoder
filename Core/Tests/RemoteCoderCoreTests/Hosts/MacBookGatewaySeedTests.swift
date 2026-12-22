import Foundation
import Testing
@testable import RemoteCoderCore

struct MacBookGatewaySeedTests {
    @Test func aMiniPlanIsRejectedEvenWhenBothSeedsAreConfigured() throws {
        let id = try #require(UUID(uuidString: "9F8C0E05-5F3B-4A0F-B55D-FAE0E2D70352"))
        let configuration = LocalConfiguration(macMiniHostname: "mini.example", macBookHostname: "macbook.example",
            codexGatewayAuthToken: "fixture-token")
        #expect(throws: GatewayHostConfiguration.MacBookSeedError.wrongHost) {
            try GatewayHostConfiguration.macBookSeed(matching: id, from: configuration)
        }
        for configuration in [LocalConfiguration(macMiniHostname: "mini.example"), LocalConfiguration()] {
            #expect(throws: GatewayHostConfiguration.MacBookSeedError.unavailable) {
                try GatewayHostConfiguration.macBookSeed(matching: id, from: configuration)
            }
        }
    }
}
