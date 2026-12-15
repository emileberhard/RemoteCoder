import Foundation

extension GatewayClient {
    func readChanges(directory: String, source: ChangeSource) async throws -> ChangeRead {
        struct Request: Encodable {
            let directory: String
            let source: ChangeSource
        }
        return try await callDecodable(
            method: "changes/read",
            params: encodeToJSONValue(Request(directory: directory, source: source)),
            timeout: timeouts.history
        )
    }

    func readChangeSummary(threadID: String, directory: String, source: ChangeSource?) async throws -> ChangeSummary {
        struct Request: Encodable {
            let threadId: String
            let directory: String
            let source: ChangeSource?
        }
        return try await callDecodable(
            method: "changes/summary",
            params: encodeToJSONValue(Request(threadId: threadID, directory: directory, source: source)),
            timeout: timeouts.history
        )
    }

    func readNewestTurnID(threadID: String) async throws -> String? {
        struct Request: Encodable {
            let threadId: String
            let sortDirection: CodexAppServerV2.SortDirection
            let limit: Int
            let itemsView: String
        }
        struct Page: Decodable {
            struct Turn: Decodable {
                let id: String
            }

            let data: [Turn]
        }
        let page: Page = try await callDecodable(
            method: "thread/turns/list",
            params: encodeToJSONValue(Request(threadId: threadID, sortDirection: .desc, limit: 1, itemsView: "notLoaded")),
            timeout: timeouts.history
        )
        return page.data.first?.id
    }

    func readReplyChanges(threadID: String, turnID: String) async throws -> TurnChanges {
        struct Request: Encodable {
            let threadId: String
            let turnId: String
        }
        let response: TurnChangesRead = try await callDecodable(
            method: "changes/turn",
            params: encodeToJSONValue(Request(threadId: threadID, turnId: turnID)),
            timeout: timeouts.history
        )
        guard case .ready(let changes) = response, changes.window == .reply(turnID),
              changes.files.allSatisfy({ $0.editId != nil && $0.originalPath != nil }),
              Set(changes.files.compactMap(\.editId)).count == changes.files.count else {
            throw CocoaError(.coderReadCorrupt)
        }
        return changes
    }

    func readTurnChanges(threadID: String, since anchor: ChangesAnchor?) async throws -> TurnChangesRead {
        struct Since: Encodable {
            let turnId: String
            let boundary: ChangesAnchor.Boundary
        }
        struct Request: Encodable {
            let threadId: String
            let since: Since?
        }
        return try await callDecodable(
            method: "changes/turn",
            params: encodeToJSONValue(Request(threadId: threadID,
                                              since: anchor.map { Since(turnId: $0.turnID, boundary: $0.boundary) })),
            timeout: timeouts.history
        )
    }
}
