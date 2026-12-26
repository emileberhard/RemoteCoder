import Foundation

struct EditsReview: Decodable, Sendable {
    struct File: Decodable, Sendable {
        enum Omission: String, Decodable, Sendable {
            case tooLarge, reviewFull, expired
        }

        let edit: TurnEdits.File
        let patch: String
        let omitted: Omission?
        let replacedInvalidUTF8: Bool

        private enum CodingKeys: String, CodingKey {
            case patch, omitted, replacedInvalidUtf8
        }

        init(edit: TurnEdits.File, patch: String, omitted: Omission? = nil, replacedInvalidUTF8: Bool = false) {
            self.edit = edit
            self.patch = patch
            self.omitted = omitted
            self.replacedInvalidUTF8 = replacedInvalidUTF8
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self.init(edit: try TurnEdits.File(from: decoder),
                      patch: try fields.decode(String.self, forKey: .patch),
                      omitted: try fields.decodeIfPresent(Omission.self, forKey: .omitted),
                      replacedInvalidUTF8: try fields.decode(Bool.self, forKey: .replacedInvalidUtf8))
        }
    }

    let complete: Bool
    let checkouts: [String]
    let files: [File]
    let unlistedFiles: Int
    let capturedAtMs: Int64

    private enum CodingKeys: String, CodingKey {
        case complete, checkouts, files, unlistedFiles, capturedAtMs
    }

    init(complete: Bool, checkouts: [String], files: [File], unlistedFiles: Int = 0, capturedAtMs: Int64) {
        self.complete = complete
        self.checkouts = checkouts
        self.files = files
        self.unlistedFiles = unlistedFiles
        self.capturedAtMs = capturedAtMs
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(complete: try fields.decode(Bool.self, forKey: .complete),
                  checkouts: try fields.decode([String].self, forKey: .checkouts),
                  files: try fields.decode([File].self, forKey: .files),
                  unlistedFiles: try fields.decode(Int.self, forKey: .unlistedFiles),
                  capturedAtMs: try fields.decode(Int64.self, forKey: .capturedAtMs))
        guard files.allSatisfy({ checkouts.indices.contains($0.edit.checkout) }) else {
            throw DecodingError.dataCorruptedError(forKey: .files, in: fields, debugDescription: "Unknown checkout")
        }
    }

    var totals: ChangeTotals {
        ChangeTotals(listed: files.lazy.map(\.edit.lines), unlistedFiles: unlistedFiles, unlistedLines: nil, isComplete: complete)
    }
}

extension GatewayClient {
    func readEdits(threadID: String, turnID: String?) async throws -> EditsReview {
        struct Request: Encodable {
            let threadId: String
            let turnId: String?
        }
        return try await callDecodable(method: "edits/read",
                                       params: encodeToJSONValue(Request(threadId: threadID, turnId: turnID)),
                                       timeout: timeouts.history)
    }
}
