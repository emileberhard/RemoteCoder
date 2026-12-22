import Testing
@testable import RemoteCoderCore

struct CodeSnippetFileTests {
    @Test(arguments: [
        ("swift", "snippet.swift"),
        ("Python", "snippet.py"),
        ("typescript title=\"app.ts\"", "snippet.ts"),
        ("yml", "snippet.yaml"),
        ("c++", "snippet.cpp"),
        (nil, "snippet.txt"),
        ("", "snippet.txt"),
        ("output", "snippet.txt"),
        ("../etc/passwd", "snippet.txt"),
    ] as [(String?, String)])
    func languageNamesTheFileByItsExtension(language: String?, filename: String) {
        #expect(CodeSnippetFile.defaultFilename(language: language) == filename)
    }
}
