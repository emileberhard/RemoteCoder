import Testing
@testable import RemoteCoderCore

struct ComposerSendStateTests {
    private static let cases: [(input: String, attachments: Bool, preparing: Bool, working: Bool, canSteer: Bool, blocked: Bool,
                                expected: ComposerSendState)] = [
        ("  \n ", false, false, false, false, false, .idle),
        (" hi ", false, false, false, false, false, .send),
        ("", true, false, false, false, false, .send),
        ("hi", false, true, false, false, false, .idle),
        ("hi", false, true, true, false, false, .working),
        ("", false, false, true, true, false, .working),
        ("hi", false, false, true, true, false, .steer),
        ("hi", false, false, true, false, false, .send),
        ("hi", false, false, false, true, true, .blocked),
        ("hi", false, false, false, false, true, .blocked),
        ("hi", false, false, true, false, true, .blocked),
    ]

    @Test(arguments: cases)
    func sendStateFollowsTheDraftTheTurnAndTheBlock(input: String, attachments: Bool, preparing: Bool, working: Bool,
                                                    canSteer: Bool, blocked: Bool, expected: ComposerSendState) {
        let state = ComposerSendState(input: input, hasAttachments: attachments, isPreparingAttachments: preparing,
                                      isWorking: working, canSteer: canSteer, isBlocked: blocked)
        #expect(state == expected)
        #expect(state.canSend == (expected == .send || expected == .steer))
    }

    @Test func steeringIsNamedForVoiceOver() {
        #expect(ComposerSendState.steer.accessibilityLabel == "Send steering message")
    }
}
