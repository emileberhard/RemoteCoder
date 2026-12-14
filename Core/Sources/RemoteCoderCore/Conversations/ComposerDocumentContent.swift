import Foundation

struct ComposerDocumentContent: Sendable, Codable, Equatable {
    enum Run: Sendable, Codable, Equatable {
        case text(String)
        case paste(PastedTextPromptBlock.Entry)
        case recording(ComposerRecordingSpan)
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
            case .recording:
                appendText()
                normalized.append(run)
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
            case .recording(let span): span.text
            }
        }.joined()
    }

    var recordings: [ComposerRecordingSpan] {
        runs.compactMap { if case .recording(let span) = $0 { span } else { nil } }
    }

    var stagedRecordingIDs: [UUID] { recordings.compactMap { $0.clip.stagedID } }

    var asDisplayText: Self {
        .init(runs: runs.map { if case .recording(let span) = $0 { .text(span.text) } else { $0 } })
    }

    var clipboardText: String {
        Self(runs: runs.filter { if case .recording = $0 { false } else { true } }).expandedText
    }

    var pasted: [PastedTextPromptBlock.Entry] {
        runs.compactMap { if case .paste(let entry) = $0 { entry } else { nil } }
    }

    var summary: String {
        runs.map { run in
            switch run {
            case .text(let text): text
            case .paste: "[Pasted text]"
            case .recording: "[Recording]"
            }
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var editorLength: Int {
        runs.reduce(0) { count, run in
            switch run {
            case .text(let text): count + text.utf16.count
            case .paste, .recording: count + 1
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
            case .paste, .recording:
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
        case .recording(let span): InlinePastedText.encodeText(span.text)
        case .paste(let entry):
            "\(InlinePastedText.start)\(entry.id.uuidString)\" bytes=\"\(entry.text.utf8.count)\">\n\(entry.text)\(InlinePastedText.end)"
        }
    }

}
