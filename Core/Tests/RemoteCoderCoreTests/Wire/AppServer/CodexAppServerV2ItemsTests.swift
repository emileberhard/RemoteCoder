import Foundation
import Testing

@testable import RemoteCoderCore

struct CodexAppServerV2ItemsTests {
    @Test(arguments: [
        (#"{"type":"agentMessage","id":"m1","text":"Done"}"#, CodexAppServerV2.ThreadItem.agentMessage(id: "m1", text: "Done")),
        (#"{"type":"agentMessage","id":"m2","text":"Soon","phase":"preamble","delivery":"deferred"}"#,
         .agentMessage(id: "m2", text: "Soon", phase: .init(rawValue: "preamble"), delivery: .init(rawValue: "deferred"))),
    ])
    func agentMessagesKeepMissingAndUnknownFields(stored: String, expected: CodexAppServerV2.ThreadItem) throws {
        let item = try JSONDecoder().decode(CodexAppServerV2.ThreadItem.self, from: Data(stored.utf8))
        #expect(item == expected)
        #expect(item.asyncQuestions == nil)
        #expect(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(item)) == JSONDecoder().decode(JSONValue.self, from: Data(stored.utf8)))
    }

    @Test func userMessageImagesDecodeInlineAndFileReferences() throws {
        let wire = #"""
        {"type":"userMessage","id":"u1","content":[
         {"type":"image","url":"data:image/png;base64,AAAA"},
         {"type":"image","fileId":"file_123","detail":"high"}]}
        """#
        let item = try JSONDecoder().decode(CodexAppServerV2.ThreadItem.self, from: Data(wire.utf8))
        guard case .userMessage(_, let content, _, _, _, _) = item,
              content.count == 2,
              case .image(let inline) = content[0],
              case .image(let file) = content[1]
        else {
            Issue.record("Expected a user message with two images"); return
        }
        #expect(inline == .inline(url: "data:image/png;base64,AAAA"))
        #expect(file == .file(id: "file_123"))

        let encoded = try JSONEncoder().encode(CodexAppServerV2.UserInput.image(.file(id: "file_123")))
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: String])
        #expect(object == ["type": "image", "fileId": "file_123"])
    }
}
