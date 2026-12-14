import Foundation

struct MarkdownImage: Sendable, Equatable {
    let url: URL
    let alt: String
}

enum MarkdownInlineRendering {
    static func parse(_ text: String) -> AttributedString {
        let span = PerfBuild.span("markdown.inline")
        defer { span.end() }
        return (try? AttributedString(markdown: text, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible))) ?? AttributedString(text)
    }

    static func standaloneVisual(_ text: String) -> MarkdownImage? {
        guard text.contains("rc-visual:"), let images = standaloneImages(parse(text)),
              images.count == 1, let image = images.first, image.url.scheme == "rc-visual" else { return nil }
        return image
    }

    private static let emptyImageAlt = "\u{FFFC}"

    static func imageAlt(_ characters: String, url: URL) -> String {
        let alt = characters.replacingOccurrences(of: emptyImageAlt, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return alt.isEmpty ? url.lastPathComponent : alt
    }

    static func standaloneImages(_ content: AttributedString) -> [MarkdownImage]? {
        var images: [MarkdownImage] = []
        var current: (url: URL, alt: String)?
        func finish() {
            guard let image = current else { return }
            images.append(MarkdownImage(url: image.url, alt: imageAlt(image.alt, url: image.url)))
            current = nil
        }
        for run in content.runs {
            let characters = String(content[run.range].characters)
            guard let url = run.imageURL, run.link == nil else {
                guard characters.allSatisfy(\.isWhitespace) else { return nil }
                finish()
                continue
            }
            if current?.url == url { current?.alt += characters } else {
                finish()
                current = (url, characters)
            }
        }
        finish()
        return images.isEmpty ? nil : images
    }
}

extension HTMLVisualReference {
    static func references(inMarkdown text: String) -> [HTMLVisualReference] {
        var seen = Set<String>()
        return text.matches(of: /\]\((rc-visual:[0-9a-f]{64})\)/).compactMap { match in
            URL(string: String(match.output.1)).flatMap(HTMLVisualReference.init(url:))
        }.filter { seen.insert($0.digest).inserted }
    }

    static func standaloneReferences(inMarkdown text: String) -> [HTMLVisualReference] {
        var fence: MarkdownFence?
        var references: [HTMLVisualReference] = []
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if let open = fence {
                if open.closes(line) { fence = nil }
                continue
            }
            if let opening = MarkdownFence(line) {
                fence = opening
                continue
            }
            if let image = MarkdownInlineRendering.standaloneVisual(String(line)), let reference = Self(url: image.url) {
                references.append(reference)
            }
        }
        return references
    }
}

struct MessageActionTarget: Sendable, Equatable {
    let message: ChatMessage
    let fragmentIDs: [UUID]
}

enum VisualReplyPart: Sendable, Equatable {
    case interior
    indirect case last(MessageActionTarget)
}

extension ChatMessage {
    func placingVisuals(from pending: inout [String: VisualRow]) -> [ChatStreamItem] {
        guard role == .codex, !pending.isEmpty, text.contains("![") else { return [.message(self)] }
        var result: [ChatStreamItem] = []
        var fence: MarkdownFence?
        var start = text.startIndex
        var firstText = true
        func appendText(until end: String.Index, streaming: Bool) {
            let body = text[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return }
            let fragmentID = firstText ? id : Self.deterministicID(for: "\(id)-part-\(result.count)")
            var fragment = ChatMessage(id: fragmentID, role: role, text: body, date: date,
                canonicalTurnID: canonicalTurnID, canonicalItemID: canonicalItemID, isStreaming: streaming)
            fragment.visualReplyPart = .interior
            result.append(.message(fragment))
            firstText = false
        }
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if let open = fence {
                if open.closes(line) { fence = nil }
                continue
            }
            if let opening = MarkdownFence(line) {
                fence = opening
                continue
            }
            let marker = line.drop(while: { $0 == " " })
            guard marker.hasPrefix("!["), line.distance(from: line.startIndex, to: marker.startIndex) <= 3 else { continue }
            let key = marker.trimmingCharacters(in: .whitespaces)
            if let visual = pending.removeValue(forKey: key) {
                appendText(until: line.startIndex, streaming: false)
                result.append(.visual(visual))
                start = line.endIndex
            } else if isStreaming, line.endIndex == text.endIndex, pending.keys.contains(where: { $0.hasPrefix(key) }) {
                appendText(until: line.startIndex, streaming: true)
                return result
            }
        }
        guard !result.isEmpty else { return [.message(self)] }
        appendText(until: text.endIndex, streaming: isStreaming)
        guard !isStreaming, let last = result.indices.last else { return result }
        let fragments = result.compactMap { if case .message(let fragment) = $0 { fragment } else { nil } }
        var source = self
        source.text = fragments.map(\.text).joined(separator: "\n\n")
        let reply = MessageActionTarget(message: source, fragmentIDs: fragments.map(\.id))
        switch result[last] {
        case .message(var fragment):
            fragment.visualReplyPart = .last(reply)
            result[last] = .message(fragment)
        case .visual(var visual):
            visual.reply = reply
            result[last] = .visual(visual)
        default: break
        }
        return result
    }
}
