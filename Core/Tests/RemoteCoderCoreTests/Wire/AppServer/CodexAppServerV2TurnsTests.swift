import Foundation
import Testing

@testable import RemoteCoderCore

struct CodexAppServerV2TurnsTests {
    private static let cyberPrograms: [([String]?, String?)] = [
        (["standard", "daybreakBlue"], "daybreakBlue"),
        (["daybreakBlue"], "daybreakBlue"),
        (["standard"], nil),
        (["daybreakRed"], nil),
        (["futureProgram", "daybreakBlue"], "daybreakBlue"),
        (["futureProgram"], nil),
        ([], nil),
        (nil, nil),
    ]

    @Test(arguments: CodexAppServerV2TurnsTests.cyberPrograms)
    func discoveredDaybreakAccessAutomaticallyReachesTheTurnRequest(programs: [String]?, expected: String?) throws {
        var wire = CodexModelFixtures.wireModel("gpt-future", name: "Future", efforts: ["medium"])
        if let programs { wire["availableAccessPrograms"] = ["cyber": programs] }
        let catalog = CodexModelCatalog(models: try CodexModelFixtures.models([wire]), fetchedAt: .now)
        let option = try #require(catalog.entry(for: "gpt-future")?.option)
        let params = CodexAppServerV2.TurnStartParams(
            threadId: "thread-1", input: [.text(text: "hello", textElements: [])], cwd: nil,
            approvalPolicy: DispatchPolicy.approvalPolicy, sandboxPolicy: DispatchPolicy.turnSandbox,
            model: option.id, cyberAccessProgram: option.automaticCyberAccessProgram,
            effort: .medium, serviceTier: nil, additionalContext: nil, clientUserMessageId: "message-1"
        )
        let object = try encodedObject(params)
        #expect(object["model"] as? String == "gpt-future")
        #expect(object["cyberAccessProgram"] as? String == expected)
        #expect(object.keys.contains("cyberAccessProgram") == (expected != nil))
    }

    private func encodedObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
