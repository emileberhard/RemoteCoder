import Foundation
import Observation
import QuartzCore

@MainActor
@Observable
private final class RenderedMessageEntry {
    private(set) var rendered: RenderedMessage?
    @ObservationIgnored var sourceBytes = 0
    var unobserved: RenderedMessage? { _rendered }

    func replace(with presentation: RenderedMessage?) { rendered = presentation }
}

/// One worker owns parsing and highlighting. Obsolete work may finish, but can
/// never overwrite a newer request or publish after retirement.
@MainActor
final class RenderedMessageStore {
    weak var retainedTranscripts: TranscriptSurfaceRetention?
    struct Input: Sendable {
        let id: UUID
        let text: String
        let inline: InlineMessageContent?
        let isStreaming: Bool
        let previous: RenderedMessage?
    }
    typealias Renderer = @Sendable ([Input]) async -> [(UUID, RenderedMessage)]
    private struct Request: Equatable { let text: String; let inline: InlineMessageContent?; let isStreaming: Bool }

    // Readers observe only their own entry, so a render, insertion or eviction
    // invalidates only the bubbles showing that message.
    private var entries: [UUID: RenderedMessageEntry] = [:]
    private var wordHaptics: [UUID: StreamingWordHaptics] = [:]
    private var sourceBytes = 0
    var presentedIDs: () -> Set<UUID> = { [] }

    subscript(id: UUID) -> RenderedMessage? { entry(id).rendered }
    func hasPendingWordHaptics(for id: UUID) -> Bool { wordHaptics[id]?.hasPending == true }

    func dropPendingWordHaptics(for id: UUID) { wordHaptics[id]?.discard() }

    func nextStreamingHaptic(for id: UUID, at time: TimeInterval) -> Float? {
        guard !isRetired else { return nil }
        return wordHaptics[id]?.next(at: time)
    }
    private var insertionOrder: [UUID] = []
    private var requested: [UUID: Request] = [:]
    private var pending: [UUID: Request] = [:]
    private var queue: [UUID] = []
    private var worker: Task<Void, Never>?
    private(set) var isRetired = false
    private var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    private let renderer: Renderer
    private static let maxEntries = 2_000
    private static let openingMessageCount = 8
    private static let maxSourceBytes = 8 * 1_024 * 1_024

    init() {
        let rendering = MarkdownRenderWorker()
        renderer = { await rendering.render($0) }
    }

    init(renderer: @escaping Renderer) { self.renderer = renderer }

    func prepare(_ messages: [ChatMessage]) async {
        ensureRendered(messages)
        await worker?.value
    }

    func prepareTail(_ messages: [ChatMessage]) async {
        await awaitRenders(of: messages.filter { $0.isStreaming && !isRendered($0) }, atMost: .milliseconds(50))
    }

    func prepareOpening(_ messages: [ChatMessage]) async {
        await awaitRenders(of: messages.suffix(Self.openingMessageCount).filter { !isRendered($0) },
            atMost: .milliseconds(150))
    }

    func hasOpeningRendered(_ messages: [ChatMessage]) -> Bool {
        messages.suffix(Self.openingMessageCount).allSatisfy { isRendered($0) }
    }

    func prepareMounting(_ messages: [ChatMessage]) async {
        await awaitRenders(of: Array(messages.filter { !isRendered($0) }.prefix(32)),
            atMost: TranscriptReadingRestoration.renderReadinessTimeout)
    }

    func hasRendered(_ messages: [ChatMessage]) -> Bool {
        tailIsReady(messages)
    }

    func htmlVisualReferences(in rows: some Sequence<TranscriptRow>) -> [HTMLVisualReference] {
        rows.flatMap { row -> [HTMLVisualReference] in
            if case .content(.visual(let visual)) = row.kind, visual.placement == .latest { return [visual.version.reference] }
            return []
        }
    }

    /// The timeout races a cancellable notification stream, not the rendering
    /// worker. A renderer that ignores cancellation cannot hold up publication.
    private func awaitRenders(of missing: [ChatMessage], atMost deadline: Duration) async {
        guard !isRetired, !missing.isEmpty, missing.count <= 32 else { return }
        ensureRendered(missing)
        let urgent = Set(missing.map(\.id))
        queue = queue.filter(urgent.contains) + queue.filter { !urgent.contains($0) }
        let id = UUID()
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        waiters[id] = continuation
        defer { waiters.removeValue(forKey: id)?.finish() }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in events {
                    if await self.tailIsReady(missing) { return }
                }
            }
            group.addTask { try? await Task.sleep(for: deadline) }
            await group.next()
            group.cancelAll()
        }
    }

    private func tailIsReady(_ messages: [ChatMessage]) -> Bool { messages.allSatisfy { isReady($0) } }

    func isReady(_ message: ChatMessage) -> Bool { isRetired || isRendered(message) }

    func isRendered(_ message: ChatMessage) -> Bool {
        entries[message.id]?.unobserved != nil
    }

    private func entry(_ id: UUID) -> RenderedMessageEntry {
        if let entry = entries[id] { return entry }
        let entry = RenderedMessageEntry()
        entries[id] = entry
        insertionOrder.append(id)
        return entry
    }

    private func remove(_ id: UUID) {
        wordHaptics[id] = nil
        retainedTranscripts?.prepareRenderChange(id, in: ObjectIdentifier(self))
        guard let entry = entries.removeValue(forKey: id) else { return }
        sourceBytes -= entry.sourceBytes
        entry.replace(with: nil)
    }

    func ensureRendered(_ messages: [ChatMessage]) {
        guard !isRetired else { return }
        for message in messages {
            if let rendered = entries[message.id]?.unobserved, rendered.isStreaming == message.isStreaming,
               rendered.sourceText == message.text, rendered.inline?.source == message.inlineContent {
                if !requested.isEmpty { requested.removeValue(forKey: message.id) }
                if !pending.isEmpty { pending.removeValue(forKey: message.id) }
                continue
            }
            let request = Request(text: message.text, inline: message.inlineContent, isStreaming: message.isStreaming)
            guard requested[message.id] != request else { continue }
            requested[message.id] = request
            if pending[message.id] == nil { queue.append(message.id) }
            pending[message.id] = request
        }
        guard worker == nil, !pending.isEmpty else { return }
        worker = Task { await drain() }
    }

    /// Drop reusable presentations, never the visible conversation's last-good
    /// values or pending renders. An in-flight user request may still complete.
    func trim() {
        let ids = presentedIDs()
        let removed = insertionOrder.filter { !ids.contains($0) }
        guard !removed.isEmpty else { return }
        removed.forEach(remove)
        insertionOrder.removeAll { !ids.contains($0) }
    }

    func retire() {
        retainedTranscripts?.retireRenderStore(ObjectIdentifier(self))
        isRetired = true
        worker?.cancel()
        for entry in entries.values { entry.replace(with: nil) }
        entries.removeAll()
        wordHaptics.removeAll()
        insertionOrder.removeAll()
        sourceBytes = 0
        presentedIDs = { [] }
        requested.removeAll()
        pending.removeAll()
        queue.removeAll()
        for waiter in waiters.values { waiter.finish() }
        waiters.removeAll()
    }

    private func drain() async {
        defer { worker = nil }
        while !queue.isEmpty && !Task.isCancelled {
            let ids = Array(queue.prefix(32))
            queue.removeFirst(ids.count)
            let input = ids.compactMap { id -> Input? in
                guard let request = pending.removeValue(forKey: id) else { return nil }
                return Input(id: id, text: request.text, inline: request.inline, isStreaming: request.isStreaming,
                             previous: entries[id]?.unobserved)
            }
            guard !input.isEmpty else { continue }
            let rendered = await renderer(input)
            guard !isRetired, !Task.isCancelled else { return }
            publish(rendered)
        }
    }

    #if DEBUG
    func renderNow(_ messages: [ChatMessage]) {
        guard !isRetired else { return }
        var highlighting = SyntaxHighlightCache()
        let rendered = messages.map { message in
            requested[message.id] = Request(text: message.text, inline: message.inlineContent, isStreaming: message.isStreaming)
            return (message.id, RenderedMessage.render(text: message.text, inline: message.inlineContent,
                                                       isStreaming: message.isStreaming, previous: entries[message.id]?.unobserved,
                                                       highlighting: &highlighting))
        }
        publish(rendered)
    }
    #endif

    private func publish(_ rendered: [(UUID, RenderedMessage)]) {
        let span = PerfBuild.span("render.publish"); defer { span.end() }
        let now = CACurrentMediaTime()
        for (id, message) in rendered {
            guard let request = requested[id], request.text == message.sourceText,
                  request.inline == message.inline?.source,
                  request.isStreaming == message.isStreaming else { continue }
            let entry = self.entry(id)
            retainedTranscripts?.prepareRenderChange(id, in: ObjectIdentifier(self))
            let bytes = message.sourceBytes
            sourceBytes += bytes - entry.sourceBytes
            entry.sourceBytes = bytes
            #if RC_PERF_HARNESS
            PerfBuild.count("renderPublish")
            #endif
            let previous = entry.unobserved
            let published = message.publishing(after: previous, at: now)
            entry.replace(with: published)
            #if os(iOS)
            if message.isStreaming || previous?.isStreaming == true {
                wordHaptics[id, default: StreamingWordHaptics()].update(begins: published.reveal.hapticBegins)
            } else {
                wordHaptics[id] = nil
            }
            #endif
            requested.removeValue(forKey: id)
        }
        evictIfNeeded()
        for waiter in waiters.values { waiter.yield() }
    }

    func evictIfNeeded() {
        guard entries.count > Self.maxEntries || sourceBytes > Self.maxSourceBytes else { return }
        let presentedIDs = presentedIDs()
        var reusableCount = entries.count
        var reusableBytes = sourceBytes
        for id in presentedIDs {
            guard let entry = entries[id] else { continue }
            reusableCount -= 1
            reusableBytes -= entry.sourceBytes
        }
        var removed: Set<UUID> = []
        for id in insertionOrder {
            guard reusableCount > Self.maxEntries || reusableBytes > Self.maxSourceBytes else { break }
            guard !presentedIDs.contains(id), let entry = entries[id] else { continue }
            reusableCount -= 1
            reusableBytes -= entry.sourceBytes
            remove(id)
            removed.insert(id)
        }
        insertionOrder.removeAll { removed.contains($0) }
    }
}

private actor MarkdownRenderWorker {
    private var highlighting = SyntaxHighlightCache()

    func render(_ input: [RenderedMessageStore.Input]) -> [(UUID, RenderedMessage)] {
        input.map { ($0.id, RenderedMessage.render(text: $0.text, inline: $0.inline, isStreaming: $0.isStreaming,
            previous: $0.previous, highlighting: &highlighting)) }
    }
}
