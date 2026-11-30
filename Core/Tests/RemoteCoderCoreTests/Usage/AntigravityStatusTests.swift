import Foundation
import Testing

@testable import RemoteCoderCore

struct AntigravityStatusTests {
    private func decode(_ json: String) throws -> AntigravityStatus {
        try JSONDecoder().decode(AntigravityStatus.self, from: Data(json.utf8))
    }

    @Test func aReadyHostReportsItsPlanAndModel() throws {
        let status = try decode(#"{"enabled":true,"status":"ok","plan":"Google AI Pro","modelAvailable":true,"error":null}"#)
        #expect(status.enabled)
        #expect(status.health == .ready)
        #expect(status.plan == "Google AI Pro")
        #expect(status.modelAvailable == true)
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

    @Test func anUnprobedOrUnrecognizedStatusStaysUnknown() throws {
        #expect(try decode(#"{"enabled":true,"status":"unknown"}"#).health == .unknown)
        #expect(try decode(#"{"enabled":true,"status":"degraded"}"#).health == .unknown)
    }
}
