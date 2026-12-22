import Testing
@testable import RemoteCoderCore

struct SyntaxHighlightingTests {
    @Test(arguments: [
        (#"let url = "https://example.com/a""#, [], [#""https://example.com/a""#]),
        (#"let url = "https://example.com/a" // actual comment"#, ["// actual comment"], [#""https://example.com/a""#]),
        (#"let text = "// literal"; let count = 42 // count"#, ["// count"], [#""// literal""#]),
        (#"let text = "Å 🐧 \"https://example.com\"" // Unicode"#, ["// Unicode"], [#""Å 🐧 \"https://example.com\"""#]),
        ("let text = \"\u{0301}literal\" // trailing comment", ["// trailing comment"], ["\"\u{0301}literal\""]),
        (#"// "https://example.com" remains a comment"#, [#"// "https://example.com" remains a comment"#], []),
        ("// Use \" to open a literal\n// let value = 42\nlet endpoint = \"https://example.com\"",
         ["// Use \" to open a literal", "// let value = 42"], [#""https://example.com""#]),
        ("// comment\rlet value = 42", ["// comment"], []),
    ])
    func commentsAndStringsStaySeparate(code: String, comments: [String], strings: [String]) {
        let tokens = SyntaxHighlighting.tokens(in: code, language: "swift")
        let commentTokens = tokens.filter { $0.kind == .comment }
        #expect(commentTokens.map { String(code[$0.range]) } == comments)
        #expect(tokens.filter { $0.kind == .string }.map { String(code[$0.range]) } == strings)
        #expect(tokens.allSatisfy { token in token.kind == .comment || !commentTokens.contains { $0.range.overlaps(token.range) } })
    }
}
