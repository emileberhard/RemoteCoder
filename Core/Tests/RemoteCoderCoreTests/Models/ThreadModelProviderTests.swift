import Foundation
import Testing
@testable import RemoteCoderCore

struct ThreadModelProviderTests {
    @Test func threadsIdentifyNativeAndExternalRoutes() throws {
        let header = try ThreadFixture.basic("copilot-thread", updatedAt: 1, fields: ["modelProvider": "copilot"])
        let restored = try JSONDecoder().decode(ConversationHeader.self, from: JSONEncoder().encode(header))

        #expect(ThreadModelProvider(restored.modelProvider, provider: AgentProvider.provider(forThreadID: restored.id)) == .external(id: "copilot"))
        #expect(ThreadModelProvider("copilot", provider: .codex)?.notice == "Runs on Copilot")
        #expect(ThreadModelProvider("openai", provider: .codex) == .native)
        #expect(ThreadModelProvider("openai", provider: .codex)?.notice == nil)
        #expect(ThreadModelProvider("claude", provider: .claude) == .native)
        #expect(ThreadModelProvider("copilot", provider: .claude) == .external(id: "copilot"))
        #expect(ThreadModelProvider(nil, provider: .codex) == nil)
    }
}
