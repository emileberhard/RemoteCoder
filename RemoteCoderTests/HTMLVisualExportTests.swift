import Foundation
import Testing
import WebKit
@testable import RemoteCoder

@MainActor
struct HTMLVisualExportTests {
    @Test(.timeLimit(.minutes(1)))
    func standaloneUsesOpaqueThemeAndScrollsPastViewport() async throws {
        let theme = HTMLVisualTheme(fontSize: 17, text: "white", secondaryText: "gray",
            background: "#123456", surface: "#eee", accent: "blue", isDark: true)
        let data = await HTMLVisualExport.standalone(
            html: "<body><main style='height:3000px'>Export</main></body>", theme: theme)
        let page = WebPage()
        defer { page.stopLoading() }
        for try await _ in page.load(html: String(decoding: data, as: UTF8.self), baseURL: URL(filePath: "/")) {}
        let result = try await page.callJavaScript("""
            const root = document.documentElement;
            window.scrollTo(0, 450);
            return [getComputedStyle(root).overflow, getComputedStyle(root).backgroundColor, String(window.scrollY)];
            """, contentWorld: .page) as? [String]
        #expect(result == ["auto", "rgb(18, 52, 86)", "450"])
    }
}
