import Foundation
import Testing
@testable import RemoteCoderCore

struct AgentCallValuesTests {
    private let callID = UUID(uuidString: "A8D0FD55-F9DC-48A2-8874-F49C08D728E1")!
    private let hostID = UUID(uuidString: "33D01743-A5F8-443B-A180-B5918096398C")!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func pushRequiresARealIdentityAndNumericExpiry() async throws {
        let data = Data(#"{"callId":"a8d0fd55-f9dc-48a2-8874-f49c08d728e1","hostId":"33d01743-a5f8-443b-a180-b5918096398c","expiresAt":1800000060}"#.utf8)
        let push = try JSONDecoder().decode(AgentCallPush.self, from: data)
        #expect(push.callId == callID)
        #expect(push.hostId == hostID)
        #expect(push.isCurrent(at: now))
        #expect(!push.isCurrent(at: now.addingTimeInterval(60)))
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AgentCallPush.self, from: Data(#"{"callId":"not-a-call","hostId":"33d01743-a5f8-443b-a180-b5918096398c","expiresAt":1800000060}"#.utf8))
        }
    }

    @Test func answeredContextUsesOnlyTheOriginAndNeverSeedsSelectedChatHistory() async throws {
        let push = AgentCallPush(callId: callID, hostId: hostID, expiresAt: 1_800_000_060)
        let status = AgentCallStatus(
            callId: callID, conversationThreadId: "claude_original", provider: "claude",
            state: .ringing, expiresAt: push.expiresAt, cwd: "/tmp/original",
            model: "opus", effort: "high"
        )
        let context = try status.voiceContext(for: push, at: now)
        #expect(context.threadID == "claude_original")
        #expect(context.realtimeSessionID == callID.uuidString.lowercased())
        #expect(context.cwd == "/tmp/original")
        #expect(context.model == "opus")
        #expect(context.effort == "high")
        #expect(context.history.isEmpty)
        #expect(context.initialItems.isEmpty)
        #expect(!context.isProvisionalThread)
    }

    @Test func staleWrongOrEndedCallCannotCreateVoiceContext() async {
        let push = AgentCallPush(callId: callID, hostId: hostID, expiresAt: 1_800_000_060)
        for (id, state, expiry, provider) in [
            (hostID, AgentCallStatus.State.ringing, push.expiresAt, "codex"),
            (callID, .ended, push.expiresAt, "codex"),
            (callID, .unresolved, push.expiresAt, "codex"),
            (callID, .ending, push.expiresAt, "codex"),
            (callID, .connected, push.expiresAt, "codex"),
            (callID, .ringing, now.timeIntervalSince1970, "codex"),
            (callID, .ringing, push.expiresAt, "unknown-harness"),
        ] {
            let status = AgentCallStatus(
                callId: id, conversationThreadId: "original", provider: provider,
                state: state, expiresAt: expiry, cwd: "/tmp/original", model: "test", effort: nil
            )
            #expect(throws: AgentIncomingCallError.self) { try status.voiceContext(for: push, at: now) }
        }
    }
}
