import Foundation
import Testing
@testable import RemoteCoderCore

struct VisualContextTests {
    private struct Fixture: Decodable {
        let name: String
        let prompt: String
        let contexts: [VisualContext]
        let summary: String
        let display: String?
    }

    @Test func sharedWireFixtures() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("protocol-fixtures/attachments/visual-context-v1-cases.json")
        let fixtures = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: file))
        for fixture in fixtures {
            let parsed = InlinePastedText.parse(AttachedFilesPromptBlock.parse(fixture.prompt)?.body ?? fixture.prompt)
            #expect((parsed?.visualContexts ?? []) == fixture.contexts, Comment(rawValue: fixture.name))
            #expect((parsed?.content.summary ?? fixture.prompt) == (fixture.display ?? fixture.summary))
            for context in fixture.contexts {
                let marker = try #require(InlinePastedText.visualContext(context))
                #expect(InlinePastedText.parse(marker)?.visualContexts == [context])
            }
        }
    }
}
