import Foundation

struct TurnEdits: Codable, Sendable, Equatable {
    struct File: Codable, Sendable, Hashable {
        struct ID: Hashable, Sendable {
            let checkout: String
            let path: String
        }

        enum Kind: String, Codable, Sendable {
            case added, edited, deleted
        }

        let path: String
        let checkout: Int
        let kind: Kind
        let lines: ChangeTotals.Lines?
        let hasPatch: Bool
    }

    let turnId: String
    let revision: Int
    let complete: Bool
    let checkouts: [String]
    let files: [File]
    let unlistedFiles: Int
    let unlistedLines: ChangeTotals.Lines?

    init(turnId: String, revision: Int, complete: Bool, checkouts: [String], files: [File],
         unlistedFiles: Int = 0, unlistedLines: ChangeTotals.Lines? = nil) {
        self.turnId = turnId
        self.revision = revision
        self.complete = complete
        self.checkouts = checkouts
        self.files = files
        self.unlistedFiles = unlistedFiles
        self.unlistedLines = unlistedLines
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(turnId: try fields.decode(String.self, forKey: .turnId),
                  revision: try fields.decode(Int.self, forKey: .revision),
                  complete: try fields.decode(Bool.self, forKey: .complete),
                  checkouts: try fields.decode([String].self, forKey: .checkouts),
                  files: try fields.decode([File].self, forKey: .files),
                  unlistedFiles: try fields.decode(Int.self, forKey: .unlistedFiles),
                  unlistedLines: try fields.decodeIfPresent(ChangeTotals.Lines.self, forKey: .unlistedLines))
        guard files.allSatisfy({ checkouts.indices.contains($0.checkout) }) else {
            throw DecodingError.dataCorruptedError(forKey: .files, in: fields, debugDescription: "Unknown checkout")
        }
    }

    func id(of file: File) -> File.ID {
        File.ID(checkout: checkouts[file.checkout], path: file.path)
    }

    var totals: ChangeTotals {
        let counted = files.compactMap(\.lines) + (unlistedLines.map { [$0] } ?? [])
        let isCounted = complete && (unlistedFiles == 0 || unlistedLines != nil)
        return ChangeTotals(files: files.count + unlistedFiles, lines: isCounted
            ? .init(additions: counted.reduce(0) { $0 + $1.additions }, deletions: counted.reduce(0) { $0 + $1.deletions }) : nil)
    }
}
