import Foundation

struct ComposerDocumentContent: Sendable, Codable, Equatable {
    enum Run: Sendable, Codable, Equatable {
        case text(String)
        case paste(PastedTextPromptBlock.Entry)
    }

    let runs: [Run]

    init(runs: [Run]) {
        var normalized: [Run] = []
        var text: [String] = []
        func appendText() {
            guard !text.isEmpty else { return }
            normalized.append(.text(text.joined()))
            text.removeAll(keepingCapacity: true)
        }
        for run in runs {
            switch run {
            case .text(let value):
                if !value.isEmpty { text.append(value) }
            case .paste(let entry):
                if entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if !entry.text.isEmpty { text.append(entry.text) }
                } else {
                    appendText()
                    normalized.append(run)
                }
            }
        }
        appendText()
        self.runs = normalized
    }

    private enum CodingKeys: String, CodingKey { case runs }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let runs = try values.decode([Run].self, forKey: .runs)
        var ids: Set<UUID> = []
        for run in runs {
            if case .paste(let entry) = run {
                guard ids.insert(entry.id).inserted, !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DecodingError.dataCorruptedError(forKey: .runs, in: values, debugDescription: "Inline pastes require unique IDs and nonempty text")
                }
            }
        }
        self.init(runs: runs)
    }

    func avoidingPasteIDs(_ existing: Set<UUID>) -> Self {
        var ids = existing
        return .init(runs: runs.map { run in
            guard case .paste(let entry) = run else { return run }
            let id = ids.insert(entry.id).inserted ? entry.id : UUID()
            ids.insert(id)
            return .paste(.init(id: id, text: entry.text))
        })
    }

    var expandedText: String {
        runs.map { run in
            switch run {
            case .text(let text): text
            case .paste(let entry): entry.text
            }
        }.joined()
    }

    var pasted: [PastedTextPromptBlock.Entry] {
        runs.compactMap { if case .paste(let entry) = $0 { entry } else { nil } }
    }

    var summary: String {
        runs.map { run in
            switch run {
            case .text(let text): text
            case .paste: "[Pasted text]"
            }
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var editorLength: Int {
        runs.reduce(0) { count, run in
            switch run {
            case .text(let text): count + text.utf16.count
            case .paste: count + 1
            }
        }
    }

    var prompt: String { runs.map(Self.encodeRun).joined() }

    func prompt(in range: Range<Int>) -> String {
        var cursor = 0
        var fragments: [String] = []
        for run in runs {
            switch run {
            case .text(let text):
                let end = cursor + text.utf16.count
                let start = max(cursor, range.lowerBound)
                let stop = min(end, range.upperBound)
                if start < stop {
                    let fragment = (text as NSString).substring(with: NSRange(location: start - cursor, length: stop - start))
                    fragments.append(InlinePastedText.encodeText(fragment, forcesLiteral: InlinePastedText.needsLiteral(text)))
                }
                cursor = end
            case .paste:
                if range.contains(cursor) { fragments.append(Self.encodeRun(run)) }
                cursor += 1
            }
            if cursor >= range.upperBound { break }
        }
        return fragments.joined()
    }

    private static func encodeRun(_ run: Run) -> String {
        switch run {
        case .text(let text): InlinePastedText.encodeText(text)
        case .paste(let entry):
            "\(InlinePastedText.start)\(entry.id.uuidString)\" bytes=\"\(entry.text.utf8.count)\">\n\(entry.text)\(InlinePastedText.end)"
        }
    }

}

enum InlinePastedText {
    static let start = "<remotecoder_pasted_text_v2 id=\""
    static let end = "\n</remotecoder_pasted_text_v2>"
    static let literalStart = "<remotecoder_literal_text_v2 bytes=\""
    static let literalEnd = "\n</remotecoder_literal_text_v2>"
    static let visualContextStart = "<remotecoder_visual_v1 bytes=\""
    static let visualContextEnd = "\n</remotecoder_visual_v1>"
    static let maximumPageSendBytes = 16 * 1024
    static let visualReplyStart = "<remotecoder_visual_reply_v1 turn=\""
    static let visualReplyEnd = "\n</remotecoder_visual_reply_v1>"

    struct Parsed: Equatable {
        let content: ComposerDocumentContent
        let visualContexts: [VisualContext]
        let visualContextRanges: [Range<String.Index>]
    }

    fileprivate static func needsLiteral(_ text: String) -> Bool {
        ["<remotecoder_pasted_text_v1>", "<remotecoder_pasted_text_v2", "<remotecoder_literal_text_v2",
         "<remotecoder_visual_reply_v1", "<remotecoder_visual_v1", AttachedFilesPromptBlock.render([])].contains(where: text.contains)
    }

    fileprivate static func encodeText(_ text: String, forcesLiteral: Bool = false) -> String {
        guard forcesLiteral || needsLiteral(text) else { return text }
        return "\(literalStart)\(text.utf8.count)\">\n\(text)\(literalEnd)"
    }

    static func visualContext(_ context: VisualContext) -> String? {
        guard context.isValid, let data = try? JSONEncoder().encode(context) else { return nil }
        return "\(visualContextStart)\(data.count)\">\n\(String(decoding: data, as: UTF8.self))\(visualContextEnd)"
    }

    static func parse(_ text: String) -> Parsed? {
        var cursor = text.startIndex
        var search = cursor
        var runs: [ComposerDocumentContent.Run] = []
        var visualContexts: [VisualContext] = []
        var visualContextRanges: [Range<String.Index>] = []
        var ids: Set<UUID> = []
        var recognized = false
        let byteCount = text.utf8.count
        while let marker = PromptMarkerSearch.range(of: "<remotecoder_", in: text, range: search..<text.endIndex) {
            search = marker.upperBound
            let tail = text[marker.lowerBound...]
            let run: ComposerDocumentContent.Run
            let next: String.Index
            if tail.hasPrefix(start) {
                let header = text.index(marker.lowerBound, offsetBy: start.count)
                guard let (entry, end) = parseEntry(in: text, after: header, byteCount: byteCount) else { continue }
                guard ids.insert(entry.id).inserted else { return nil }
                run = .paste(entry)
                next = end
            } else if tail.hasPrefix(literalStart) {
                let header = text.index(marker.lowerBound, offsetBy: literalStart.count)
                guard let (literal, end) = parseLiteral(in: text, after: header, byteCount: byteCount) else { continue }
                run = .text(literal)
                next = end
            } else if tail.hasPrefix(visualContextStart) {
                let header = text.index(marker.lowerBound, offsetBy: visualContextStart.count)
                guard let (payload, end) = parseLengthMarked(in: text, after: header, closing: visualContextEnd, byteCount: byteCount),
                      !payload.contains("\n"),
                      let context = try? JSONDecoder().decode(VisualContext.self, from: Data(payload.utf8)),
                      context.isValid else { continue }
                visualContexts.append(context)
                visualContextRanges.append(marker.lowerBound..<end)
                run = .text("")
                next = end
            } else if tail.hasPrefix(visualReplyStart) {
                let header = text.index(marker.lowerBound, offsetBy: visualReplyStart.count)
                guard let (reply, end) = parseVisualReply(in: text, after: header, byteCount: byteCount) else { continue }
                run = .text(reply)
                next = end
            } else { continue }
            if cursor < marker.lowerBound {
                let prefix = String(text[cursor..<marker.lowerBound])
                if tail.hasPrefix(visualContextStart) {
                    runs.append(.text(prefix.replacing(/[ \t\r\n]+$/, with: "")))
                } else {
                    runs.append(.text(prefix))
                }
            }
            runs.append(run)
            recognized = true
            cursor = next
            search = next
        }
        guard recognized else { return nil }
        if cursor < text.endIndex { runs.append(.text(String(text[cursor...]))) }
        if !visualContexts.isEmpty, case .text(let last) = runs.last {
            runs[runs.count - 1] = .text(last.replacing(/[ \t\r\n]+$/, with: ""))
        }
        return Parsed(content: ComposerDocumentContent(runs: runs), visualContexts: visualContexts,
                      visualContextRanges: visualContextRanges)
    }

    static func withoutTrailingVisualContexts(_ text: String) -> Substring {
        guard text.hasSuffix(visualContextEnd), let parsed = parse(text) else { return text[...] }
        var end = text.endIndex
        for range in parsed.visualContextRanges.reversed() {
            guard text[range.upperBound..<end].allSatisfy(\.isWhitespace),
                  text[..<range.lowerBound].hasSuffix("\n\n") else { break }
            end = range.lowerBound
        }
        var prefix = text[..<end]
        while end != text.endIndex, prefix.last?.isWhitespace == true { prefix.removeLast() }
        return prefix
    }

    private static func parseVisualReply(in text: String, after start: String.Index, byteCount: Int) -> (String, String.Index)? {
        let header = text[start...].prefix(228)
        guard let visual = header.range(of: "\" visual=\""),
              let bytes = header[visual.upperBound...].range(of: "\" bytes=\""),
              let headerEnd = header[bytes.upperBound...].range(of: "\">\n"),
              let turn = Optional(header[..<visual.lowerBound]), !turn.isEmpty, turn.utf8.count <= 128,
              turn.utf8.allSatisfy({ (33...126).contains($0) && $0 != 34 && $0 != 60 && $0 != 62 }),
              HTMLVisualReference.isDigest(String(header[visual.upperBound..<bytes.lowerBound])),
              let (payload, next) = parsePayload(in: text, start: headerEnd.upperBound,
                  lengthText: String(header[bytes.upperBound..<headerEnd.lowerBound]), end: visualReplyEnd, byteCount: byteCount),
              !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              payload.utf8.count <= maximumPageSendBytes else { return nil }
        return (payload, next)
    }

    private static func parseLiteral(in text: String, after start: String.Index, byteCount: Int) -> (String, String.Index)? {
        parseLengthMarked(in: text, after: start, closing: literalEnd, byteCount: byteCount)
    }

    private static func parseLengthMarked(in text: String, after start: String.Index, closing: String, byteCount: Int) -> (String, String.Index)? {
        let header = text[start...].prefix(14)
        guard let headerEnd = header.range(of: "\">\n") else { return nil }
        let lengthText = String(header[..<headerEnd.lowerBound])
        return parsePayload(in: text, start: headerEnd.upperBound, lengthText: lengthText, end: closing, byteCount: byteCount)
    }

    private static func parseEntry(in text: String, after start: String.Index, byteCount: Int) -> (PastedTextPromptBlock.Entry, String.Index)? {
        let header = text[start...].prefix(100)
        guard let headerEnd = header.range(of: ">\n") else { return nil }
        let fields = header[..<headerEnd.lowerBound].components(separatedBy: "\"")
        guard fields.count == 4, fields[1] == " bytes=", fields[3].isEmpty,
              let id = UUID(uuidString: fields[0]),
              let (payload, next) = parsePayload(in: text, start: headerEnd.upperBound, lengthText: fields[2], end: end, byteCount: byteCount) else { return nil }
        guard !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (.init(id: id, text: payload), next)
    }

    private static func parsePayload(in text: String, start: String.Index, lengthText: String, end: String, byteCount: Int) -> (String, String.Index)? {
        guard lengthText.count <= 10, let length = Int(lengthText), length > 0, length <= byteCount, String(length) == lengthText,
              let payloadEnd = text.utf8.index(start, offsetBy: length, limitedBy: text.endIndex),
              let boundary = payloadEnd.samePosition(in: text.unicodeScalars),
              text.unicodeScalars[boundary...].starts(with: end.unicodeScalars) else { return nil }
        return (String(text.unicodeScalars[start..<boundary]), text.unicodeScalars.index(boundary, offsetBy: end.unicodeScalars.count))
    }
}
