import Foundation

enum TranscriptSearch {
    static func matchingRowIDs(_ query: String, in items: [ChatStreamItem]) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return items.compactMap { item in
            let text: String
            switch item {
            case .message(let message): text = searchableText(of: message)
            case .agentInput(let row): text = row.input.text
            default: return nil
            }
            guard text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            else { return nil }
            return item.id
        }
    }

    private static func searchableText(of message: ChatMessage) -> String {
        guard let replies = message.questionReplies, !replies.isEmpty else { return message.text }
        return replies.map { "\($0.question)\n\($0.answer)" }.joined(separator: "\n\n")
    }
}
