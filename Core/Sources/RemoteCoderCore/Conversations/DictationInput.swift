import Foundation

enum DictationInputMode: String, Codable, Hashable, Sendable {
    case direct, file, text
}

struct DictationUploadReference: Codable, Equatable, Sendable {
    let uploadId: String
    let sha256: String
}

struct DictationDelivery: Codable, Equatable, Sendable {
    enum Mode: String, Codable, Sendable {
        case audio, file, text
    }

    let ordinal: Int
    let mode: Mode
    let reason: String?
}

struct ConversationInput: Codable, Equatable, Sendable, ExpressibleByStringLiteral {
    static let audioOnlyLabel = "[Audio recording — no transcript]"
    static let maximumDictationClips = 63
    static let dictationLimitReason = "Too many recordings in one message."

    let parts: [CodexAppServerV2.UserInput]

    init(parts: [CodexAppServerV2.UserInput]) { self.parts = parts }
    init(_ text: String) { parts = [.text(text: text, textElements: [])] }
    init(stringLiteral value: String) { self.init(value) }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let text = try? value.decode(String.self) { self.init(text) }
        else { self.init(parts: try value.decode([CodexAppServerV2.UserInput].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        if parts.count == 1, case .text(let text, let elements) = parts[0], elements.isEmpty {
            try value.encode(text)
        } else {
            try value.encode(parts)
        }
    }

    var text: String { parts.compactMap(\.displayText).joined() }

    var hasDictation: Bool { parts.contains { if case .dictation = $0 { true } else { false } } }

    func wireInput(supportsAudio: Bool) -> [CodexAppServerV2.UserInput] {
        if supportsAudio, hasDictation { return parts }
        return [.text(text: text.trimmingCharacters(in: .whitespacesAndNewlines), textElements: [])]
    }

    static func compacting(_ parts: [CodexAppServerV2.UserInput]) -> (input: Self, overflow: [Int]) {
        var kept: [CodexAppServerV2.UserInput] = []
        var text: [String] = []
        var overflow: [Int] = []
        var ordinal = 0

        func flushText() {
            if !text.isEmpty {
                kept.append(.text(text: text.joined(), textElements: []))
                text.removeAll(keepingCapacity: true)
            }
        }

        for part in parts {
            switch part {
            case .text(let fragment, let elements) where elements.isEmpty:
                if !fragment.isEmpty { text.append(fragment) }
            case .dictation(let fragment, _):
                if ordinal < maximumDictationClips {
                    flushText()
                    kept.append(part)
                } else {
                    text.append(fragment)
                    overflow.append(ordinal)
                }
                ordinal += 1
            default:
                flushText()
                kept.append(part)
            }
        }
        flushText()
        return (.init(parts: kept), overflow)
    }

    func retainingDictation(in updatedText: String, removing removed: [Range<String.Index>]) -> (input: Self, sourceOrdinals: [Int]) {
        let original = text
        var position = original.utf8.startIndex
        var cursor = updatedText.utf8.startIndex
        var retained: [CodexAppServerV2.UserInput] = []
        var sourceOrdinals: [Int] = []
        var ordinal = 0
        for part in parts {
            guard let fragment = part.displayText else { continue }
            let end = original.utf8.index(position, offsetBy: fragment.utf8.count)
            defer { position = end }
            guard case .dictation = part else { continue }
            defer { ordinal += 1 }
            guard removed.allSatisfy({ !$0.overlaps(position..<end) }) else { continue }
            let preceding = original.utf8.distance(from: original.startIndex, to: position)
            let trimmed = removed.filter { $0.upperBound <= position }.reduce(0) { count, range in
                count + original.utf8.distance(from: range.lowerBound, to: range.upperBound)
            }
            guard let start = updatedText.utf8.index(updatedText.utf8.startIndex, offsetBy: preceding - trimmed, limitedBy: updatedText.utf8.endIndex),
                  let finish = updatedText.utf8.index(start, offsetBy: fragment.utf8.count, limitedBy: updatedText.utf8.endIndex),
                  updatedText.utf8[start..<finish].elementsEqual(fragment.utf8) else { continue }
            if cursor < start { retained.append(.text(text: String(decoding: updatedText.utf8[cursor..<start], as: UTF8.self), textElements: [])) }
            retained.append(part)
            sourceOrdinals.append(ordinal)
            cursor = finish
        }
        if cursor < updatedText.utf8.endIndex {
            retained.append(.text(text: String(decoding: updatedText.utf8[cursor...], as: UTF8.self), textElements: []))
        }
        return (.init(parts: retained), sourceOrdinals)
    }
}

extension CodexAppServerV2.UserInput {
    var displayText: String? {
        switch self {
        case .text(let text, _), .dictation(let text, _): text
        default: nil
        }
    }
}

struct ComposerDocumentFragment: Sendable {
    let content: ComposerDocumentContent
    var dictations: [ComposerDictationRestore] = []

    func dispatchParts() -> [(text: String, clip: ComposerDictationClip?)] {
        var location = 0
        var clips = dictations.filter { $0.clip != nil }
        if clips.isEmpty {
            var result: [(String, ComposerDictationClip?)] = []
            var pending = ""
            for run in content.runs {
                let value = ComposerDocumentContent.encodeRun(run)
                if case .recording(let span) = run {
                    if !pending.isEmpty { result.append((pending, nil)); pending = "" }
                    result.append((value, span.clip))
                } else {
                    pending += value
                }
            }
            if !pending.isEmpty || result.isEmpty { result.append((pending, nil)) }
            return result
        }
        for run in content.runs {
            switch run {
            case .recording(let span):
                clips.append(.init(location: location, length: 1, clip: span.clip))
                location += 1
            case .paste: location += 1
            case .text(let text): location += text.utf16.count
            }
        }
        clips.sort { $0.location < $1.location }
        var result: [(String, ComposerDictationClip?)] = []
        var cursor = 0
        for range in clips where range.location >= cursor && range.end <= content.editorLength && range.length > 0 {
            if range.location > cursor {
                result.append((content.prompt(in: cursor..<range.location), nil))
            }
            result.append((content.prompt(in: range.location..<range.end), range.clip))
            cursor = range.end
        }
        if cursor < content.editorLength { result.append((content.prompt(in: cursor..<content.editorLength), nil)) }
        return result
    }
}

extension ConversationInput {
    func restoreDictations(in content: ComposerDocumentContent) -> ComposerDocumentFragment {
        var runs: [ComposerDocumentContent.Run] = []
        var cursor = 0
        var location = 0
        let length = content.editorLength
        for part in parts {
            guard let text = part.displayText else { continue }
            let decoded = Self.decodeDraftText(text)
            let end = location + decoded.editorLength
            defer { location = end }
            guard case .dictation(_, let reference) = part,
                  decoded.pasted.isEmpty, end > location, end <= length,
                  Self.decodeDraftText(content.prompt(in: location..<end)) == decoded else { continue }
            if cursor < location {
                runs += Self.decodeDraftText(content.prompt(in: cursor..<location)).runs
            }
            let transcript = decoded.expandedText
            runs.append(.recording(.init(id: UUID(), transcript: transcript == Self.audioOnlyLabel ? nil : transcript,
                                         everyone: nil, clip: .uploaded(reference))))
            cursor = end
        }
        guard cursor > 0 else { return .init(content: content) }
        if cursor < length { runs += Self.decodeDraftText(content.prompt(in: cursor..<length)).runs }
        return .init(content: .init(runs: runs))
    }

    private static func decodeDraftText(_ text: String) -> ComposerDocumentContent {
        InlinePastedText.parse(text)?.content ?? .init(runs: [.text(text)])
    }
}
