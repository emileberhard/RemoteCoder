import Foundation

struct DiffHunk: Equatable, Sendable {
    let oldStart: Int
    let newStart: Int
    let oldCount: Int
    let newCount: Int
    let lines: [DiffLine]
}

struct DiffLine: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case context, addition, deletion
    }

    let kind: Kind
    let text: String
    let oldNumber: Int?
    let newNumber: Int?
    var lacksFinalNewline = false
}

enum UnifiedDiff {
    static func hunks(in patch: String) -> [DiffHunk] {
        var hunks: [HunkBuilder] = []
        for line in patch.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).lazy.map(Substring.init) {
            if let next = HunkBuilder(header: line) {
                hunks.append(next)
            } else if !hunks.isEmpty {
                hunks[hunks.count - 1].append(line)
            }
        }
        return hunks.map { $0.build() }
    }
}

private struct HunkBuilder {
    let oldStart: Int
    let newStart: Int
    let oldCount: Int
    let newCount: Int
    var oldNumber: Int
    var newNumber: Int
    var lines: [DiffLine] = []

    init?(header line: Substring) {
        let fields = line.split(separator: " ", maxSplits: 3)
        guard fields.count == 4, fields[0] == "@@", fields[3] == "@@", let old = Self.range(fields[1], sign: "-"),
              let new = Self.range(fields[2], sign: "+") else { return nil }
        (oldStart, oldCount) = old
        (newStart, newCount) = new
        oldNumber = oldStart
        newNumber = newStart
    }

    mutating func append(_ line: Substring) {
        guard let marker = line.unicodeScalars.first else { return }
        var text = Substring(line.unicodeScalars.dropFirst())
        if text.unicodeScalars.last == "\r" { text = Substring(text.unicodeScalars.dropLast()) }
        switch marker {
        case "-":
            lines.append(DiffLine(kind: .deletion, text: String(text), oldNumber: oldNumber, newNumber: nil))
            oldNumber += 1
        case "+":
            lines.append(DiffLine(kind: .addition, text: String(text), oldNumber: nil, newNumber: newNumber))
            newNumber += 1
        case " ":
            lines.append(DiffLine(kind: .context, text: String(text), oldNumber: oldNumber, newNumber: newNumber))
            oldNumber += 1
            newNumber += 1
        case "\\" where !lines.isEmpty:
            lines[lines.count - 1].lacksFinalNewline = true
        default:
            break
        }
    }

    func build() -> DiffHunk {
        DiffHunk(oldStart: oldStart, newStart: newStart, oldCount: oldCount, newCount: newCount, lines: lines)
    }

    private static func range(_ token: Substring, sign: Character) -> (start: Int, count: Int)? {
        let parts = token.dropFirst().split(separator: ",")
        guard token.first == sign, parts.count == 2, let start = Int(parts[0]), let count = Int(parts[1]) else { return nil }
        return (start, count)
    }
}
