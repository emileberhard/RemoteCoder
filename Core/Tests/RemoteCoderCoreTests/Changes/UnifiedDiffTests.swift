import Foundation
import Testing
@testable import RemoteCoderCore

struct UnifiedDiffTests {
    @Test func hunksNumberEachSideAndKeepContentThatLooksLikeAHeader() {
        let hunks = UnifiedDiff.hunks(in: """
        @@ -10,3 +10,4 @@
             let a = 1
        -    let b = 2
        +    let b = 3
        +    let c = 4
             let d = 5
        \\ No newline at end of file
        @@ -40,1 +41,2 @@
        --- a/old
        +++ b/new
        +@@ -1,1 +1,1 @@

        """)
        #expect(hunks.map { [$0.oldStart, $0.oldCount, $0.newStart, $0.newCount] } == [[10, 3, 10, 4], [40, 1, 41, 2]])
        #expect(hunks[0].lines == [
            DiffLine(kind: .context, text: "    let a = 1", oldNumber: 10, newNumber: 10),
            DiffLine(kind: .deletion, text: "    let b = 2", oldNumber: 11, newNumber: nil),
            DiffLine(kind: .addition, text: "    let b = 3", oldNumber: nil, newNumber: 11),
            DiffLine(kind: .addition, text: "    let c = 4", oldNumber: nil, newNumber: 12),
            DiffLine(kind: .context, text: "    let d = 5", oldNumber: 12, newNumber: 13, lacksFinalNewline: true),
        ])
        #expect(hunks[1].lines == [
            DiffLine(kind: .deletion, text: "-- a/old", oldNumber: 40, newNumber: nil),
            DiffLine(kind: .addition, text: "++ b/new", oldNumber: nil, newNumber: 41),
            DiffLine(kind: .addition, text: "@@ -1,1 +1,1 @@", oldNumber: nil, newNumber: 42),
        ])
        #expect(UnifiedDiff.hunks(in: "").isEmpty)
    }

    @Test func crlfLinesSplitAndKeepTheirKinds() {
        #expect(UnifiedDiff.hunks(in: "@@ -1,2 +1,2 @@\n a\r\n-b\r\n+c\r\n").first?.lines == [
            DiffLine(kind: .context, text: "a", oldNumber: 1, newNumber: 1),
            DiffLine(kind: .deletion, text: "b", oldNumber: 2, newNumber: nil),
            DiffLine(kind: .addition, text: "c", oldNumber: nil, newNumber: 2),
        ])
    }

    @Test func reviewNotesBecomeOnePromptGroupedByCheckout() {
        func note(_ path: String, _ line: Int, _ side: DiffLine.Kind, _ excerpt: String, _ text: String, in checkout: String = "/r") -> ReviewNote {
            ReviewNote(anchor: .init(file: .init(checkout: checkout, path: path), line: line, side: side, excerpt: excerpt), text: text)
        }
        let blank = note("c.swift", 1, .context, "x", "  ")
        #expect(ReviewNote.prompt([
            note("a.swift", 12, .addition, "let x = 1", " Use a constant. "),
            note("b.swift", 3, .deletion, "old()", "Keep this call."),
            blank,
            note("d.js", 1, .addition, String(repeating: "x", count: 300), "Minified.", in: "/notes"),
        ]) == """
        Review comments on your changes in /r:

        a.swift:12
        > + let x = 1
        Use a constant.

        b.swift:3 (removed line)
        > - old()
        Keep this call.

        Review comments on your changes in /notes:

        d.js:1
        > + \(String(repeating: "x", count: 200))…
        Minified.
        """)
        #expect(ReviewNote.prompt([blank]) == nil)
    }
}
