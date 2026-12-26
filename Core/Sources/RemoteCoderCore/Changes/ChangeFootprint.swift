import Foundation

struct ChangeFootprint: Sendable, Equatable {
    struct File: Sendable, Equatable, Identifiable {
        let id: TurnEdits.File.ID
        let kind: TurnEdits.File.Kind
        let name: String
        let directory: String
        let directoryInArea: String
        let lines: ChangeTotals.Lines?
    }

    struct Area: Sendable, Equatable, Identifiable {
        let id: String
        let name: String
        let files: [File]
        let lines: ChangeTotals.Lines?
    }

    static let directlyListedFiles = 3
    static let maximumAreas = 6

    let turnID: String
    let files: [File]
    let areas: [Area]
    let fileCount: Int
    let lines: ChangeTotals.Lines?
    let isComplete: Bool

    init?(_ edits: TurnEdits) {
        self.init(turnID: edits.turnId, files: edits.files, checkouts: edits.checkouts, totals: edits.totals, isComplete: edits.complete)
    }

    init?(_ review: EditsReview, turnID: String) {
        self.init(turnID: turnID, files: review.files.map(\.edit), checkouts: review.checkouts, totals: review.totals,
                  isComplete: review.complete)
    }

    private init?(turnID: String, files edited: [TurnEdits.File], checkouts: [String], totals: ChangeTotals, isComplete: Bool) {
        guard !edited.isEmpty else { return nil }
        let located = edited.map { Located($0, checkouts: checkouts) }
        self.turnID = turnID
        fileCount = totals.files
        lines = totals.lines
        self.isComplete = isComplete
        guard located.count > Self.directlyListedFiles else {
            files = located.map { $0.file(below: 0) }
            areas = []
            return
        }
        areas = Self.areas(of: located, isComplete: isComplete)
        files = areas.flatMap(\.files)
    }

    private struct Located {
        let id: TurnEdits.File.ID
        let source: TurnEdits.File
        let name: String
        let folders: [String]

        init(_ source: TurnEdits.File, checkouts: [String]) {
            var parts = source.path.split(separator: "/").map(String.init)
            id = TurnEdits.File.ID(checkout: checkouts[source.checkout], path: source.path)
            self.source = source
            name = parts.popLast() ?? source.path
            folders = checkouts.count > 1 ? [(id.checkout as NSString).lastPathComponent] + parts : parts
        }

        func file(below depth: Int) -> File {
            File(id: id, kind: source.kind, name: name, directory: folders.joined(separator: "/"),
                 directoryInArea: folders.dropFirst(depth).joined(separator: "/"), lines: source.lines)
        }
    }

    private static func areas(of located: [Located], isComplete: Bool) -> [Area] {
        let first = located[0].folders
        let depth = located.dropFirst().reduce(first.count) { depth, file in
            zip(first.prefix(depth), file.folders).prefix { $0 == $1 }.count
        }
        var order: [String] = []
        var grouped: [String: [Located]] = [:]
        for file in located {
            let folder = file.folders.count > depth ? file.folders[depth] : ""
            if grouped[folder] == nil { order.append(folder) }
            grouped[folder, default: []].append(file)
        }
        let ranked = order.enumerated().sorted {
            let left = grouped[$0.element]?.count ?? 0, right = grouped[$1.element]?.count ?? 0
            return left == right ? $0.offset < $1.offset : left > right
        }.map(\.element)
        let shown = ranked.count > maximumAreas ? maximumAreas - 1 : ranked.count
        func area(id: String, name: String, files: [File]) -> Area {
            let counted = files.compactMap(\.lines)
            let isCounted = !counted.isEmpty && (isComplete || counted.count == files.count)
            return Area(id: id, name: name, files: files, lines: isCounted
                ? .init(additions: counted.reduce(0) { $0 + $1.additions }, deletions: counted.reduce(0) { $0 + $1.deletions }) : nil)
        }
        var areas = ranked.prefix(shown).map { folder in
            area(id: folder, name: folder.isEmpty ? first.prefix(depth).last ?? "Top level" : folder,
                 files: (grouped[folder] ?? []).map { $0.file(below: folder.isEmpty ? depth : depth + 1) })
        }
        if shown < ranked.count {
            areas.append(area(id: "/", name: "Other", files: ranked.dropFirst(shown).flatMap { folder in
                (grouped[folder] ?? []).map { $0.file(below: depth) }
            }))
        }
        return areas
    }
}
