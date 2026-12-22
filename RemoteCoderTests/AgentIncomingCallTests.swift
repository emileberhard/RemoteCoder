import Foundation
import CallKit
import AVFoundation
@preconcurrency import WebRTC
import Testing
@testable import RemoteCoder

struct AgentIncomingCallTests {
    private let callID = UUID(uuidString: "A8D0FD55-F9DC-48A2-8874-F49C08D728E1")!
    private let hostID = UUID(uuidString: "33D01743-A5F8-443B-A180-B5918096398C")!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    @Test func systemCallPreparationAppliesDuplexAudioBeforeActivation() async throws {
        let session = RTCAudioSession.sharedInstance()
        let category = session.category
        let mode = session.mode
        let options = session.categoryOptions
        let manual = session.useManualAudio
        let enabled = session.isAudioEnabled
        defer {
            session.lockForConfiguration()
            defer { session.unlockForConfiguration() }
            try? session.setCategory(AVAudioSession.Category(rawValue: category), mode: AVAudioSession.Mode(rawValue: mode), options: options)
            session.useManualAudio = manual
            session.isAudioEnabled = enabled
        }
        do {
            session.lockForConfiguration()
            defer { session.unlockForConfiguration() }
            try session.setCategory(.ambient, mode: .default, options: [])
        }
        let wasActive = session.isActive
        try RealtimeVoiceAudioSession.configureForSystemCall()
        #expect(session.category == AVAudioSession.Category.playAndRecord.rawValue)
        #expect(session.mode == AVAudioSession.Mode.voiceChat.rawValue)
        #expect(session.useManualAudio)
        #expect(!session.isAudioEnabled)
        #expect(session.isActive == wasActive)
    }

    @Test func incomingFailureNamesFocusWithoutLosingTheProviderCode() async throws {
        let error = NSError(domain: CXErrorDomainIncomingCall, code: 3)
        let failure = AgentCallFailure(error)
        #expect(failure.reason == "filteredByDoNotDisturb")
        #expect(failure.domain == CXErrorDomainIncomingCall)
        #expect(failure.code == 3)
        let record = AgentCallDiagnostic(
            ts: now, uptime: 42, processID: 123, callId: callID, hostId: hostID,
            stage: "reportIncomingFailed", detail: "", failure: failure
        )
        let json = try #require(JSONSerialization.jsonObject(with: record.encodedLine()) as? [String: Any])
        #expect(json["recordType"] as? String == "agentCall")
        #expect(json["callId"] as? String == callID.uuidString)
        #expect(json["ts"] as? String == "2027-01-15T08:00:00.000Z")
        #expect((json["failure"] as? [String: Any])?["reason"] as? String == "filteredByDoNotDisturb")
    }
}
