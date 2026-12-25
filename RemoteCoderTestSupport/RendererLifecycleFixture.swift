import CryptoKit
import Foundation
import Observation
import SwiftUI
import Testing
import WebKit
@testable import RemoteCoder

extension HTMLVisualReference {
    static func fixture(_ html: String) throws -> HTMLVisualReference {
        let digest = SHA256.hash(data: Data(html.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = try #require(URL(string: "rc-visual:" + digest))
        return try #require(HTMLVisualReference(url: url))
    }
}

@MainActor
protocol HTMLVisualRendererSuite {}

extension HTMLVisualRendererSuite {
    var html: String { "<body><div id='content' style='height:80px'>Content</div></body>" }
    var theme: HTMLVisualTheme {
        HTMLVisualTheme(fontSize: 17, text: "black", secondaryText: "gray",
            background: "white", surface: "white", accent: "blue", isDark: false)
    }
    static var unconstrained: AppEnergyPolicy { AppEnergyPolicy(isLowPowerModeEnabled: false, thermalState: .nominal) }

    func withFixture(_ operation: (RendererLifecycleFixture) async throws -> Void) async throws {
        let reference = try HTMLVisualReference.fixture(html)
        let fixture = try RendererLifecycleFixture(reference: reference,
            key: HTMLVisualLayoutKey(digest: reference.digest, width: 320, theme: theme), html: html)
        await fixture.renderer.load()
        do {
            try await operation(fixture)
            try await fixture.close()
        } catch {
            try? await fixture.close()
            throw error
        }
    }

    func withPreparationHost(_ fixture: RendererLifecycleFixture, documents: [String]? = nil,
                             access: any HostFileAccess = RendererCacheOnlyAccess(),
                             energyPolicy: AppEnergyPolicy = Self.unconstrained,
                             preparation: HTMLVisualPreparation? = nil,
                             _ operation: (RendererPreparationHost) async throws -> Void) async throws {
        let (source, references) = try await fixture.source(documents ?? [html], access: access, preparation: preparation)
        let controller = PlatformHostingController(rootView: preparationHost(source, energyPolicy: energyPolicy))
        fixture.window.show(controller)
        do {
            try await wait { source.preparation.layoutContext.theme != nil && source.preparation.layoutContext.displayScale != nil }
            try await operation(RendererPreparationHost(source: source, references: references, view: controller.view))
        } catch {
            fixture.window.close()
            await source.documents.retire()
            throw error
        }
        fixture.window.close()
        await source.documents.retire()
    }

    func preparationHost(_ source: HTMLVisualSource, energyPolicy: AppEnergyPolicy = Self.unconstrained) -> some View {
        HTMLVisualPreparationHost()
            .environment(\.htmlVisualSource, source)
            .environment(\.appEnergyPolicy, energyPolicy)
            .environment(\.htmlVisualTheme, theme)
            .environment(\.displayScale, 3)
            .environment(\.scenePhase, .active)
            .environment(AppThemeStore())
    }

    func withInlineVisual<Content: View>(_ fixture: RendererLifecycleFixture, html: String? = nil,
                                         visibility: TranscriptVisibility? = nil, captureAllowed: Bool = true,
                                         @ViewBuilder content: (HTMLVisualSource) -> Content,
                                         _ operation: (HTMLVisualSource, PlatformView) async throws -> Void) async throws {
        let (source, _) = try await fixture.source([html ?? self.html])
        let controller = PlatformHostingController(rootView: content(source)
            .environment(\.htmlVisualSource, source)
            .environment(\.htmlVisualTheme, theme)
            .environment(\.htmlVisualCaptureAllowed, captureAllowed)
            .environment(\.scenePhase, .active)
            .environment(AppThemeStore()))
        fixture.window.show(controller)
        do {
            try await operation(source, controller.view)
        } catch {
            visibility?.setVisibleRowIDs([])
            source.preparation.cancelDemand()
            fixture.window.close()
            await source.documents.retire()
            throw error
        }
        visibility?.setVisibleRowIDs([])
        source.preparation.cancelDemand()
        fixture.window.close()
        await source.documents.retire()
    }
}

@MainActor
struct RendererPreparationHost {
    let source: HTMLVisualSource
    let references: [HTMLVisualReference]
    let view: PlatformView
    var preparation: HTMLVisualPreparation { source.preparation }
}

@MainActor
@Observable
final class RendererLifecycleFixture {
    private static let webContent = HTMLVisualWebContent()
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let window: HostedWindow
    let renderer: HTMLVisualRenderer
    let reference: HTMLVisualReference
    @ObservationIgnored private(set) weak var controller: PlatformViewController?
    private let key: HTMLVisualLayoutKey
    private let html: String
    private let cache: HTMLVisualPresentationCache
    var instances: [HTMLVisualInstance] = []
    var widths: [ObjectIdentifier: CGFloat] = [:]
    @ObservationIgnored var pins: [ObjectIdentifier: [Bool]] = [:]
    @ObservationIgnored private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(reference: HTMLVisualReference, key: HTMLVisualLayoutKey, html: String) throws {
        window = try HostedWindow.forWebViews()
        cache = HTMLVisualPresentationCache(directory: directory.appending(path: "presentations"), clock: ContinuousClock())
        renderer = HTMLVisualRenderer(cache: cache, webContent: Self.webContent)
        self.reference = reference
        self.key = key
        self.html = html
        let controller = PlatformHostingController(rootView: RendererLifecycleView(fixture: self))
        self.controller = controller
        window.show(controller)
    }

    func source(_ documents: [String], access: any HostFileAccess = RendererCacheOnlyAccess(),
                preparation: HTMLVisualPreparation? = nil) async throws -> (HTMLVisualSource, [HTMLVisualReference]) {
        let hostID = UUID()
        let cache = HTMLVisualDocumentCache(directory: directory.appending(path: "documents-\(UUID().uuidString)"),
            writer: HTMLVisualDocumentFileWriter())
        var references: [HTMLVisualReference] = []
        for document in documents {
            let reference = try HTMLVisualReference.fixture(document)
            let file = directory.appending(path: "source-\(UUID().uuidString).html")
            try await Self.write(document, to: file)
            _ = try await cache.store(hostID: hostID, reference: reference, source: file)
            references.append(reference)
        }
        let store = HTMLVisualDocumentStore(hostID: hostID, access: access, cache: cache)
        return (HTMLVisualSource(hostID: hostID, documents: store, renderer: renderer,
            preparation: preparation ?? HTMLVisualPreparation(renderer: renderer)), references)
    }

    @discardableResult
    func start() -> HTMLVisualInstance {
        let instance = HTMLVisualInstance(surface: .inline)
        start(instance)
        return instance
    }

    func start(_ instance: HTMLVisualInstance) {
        start(instance, document: { self.html })
    }

    func startHoldingDocument(_ instance: HTMLVisualInstance) {
        start(instance, document: {
            for await _ in AsyncStream<Void>.makeStream().stream {}
            throw CancellationError()
        })
    }

    private func start(_ instance: HTMLVisualInstance,
                       document: @escaping @MainActor () async throws -> String) {
        if !instances.contains(where: { $0 === instance }) { instances.append(instance) }
        let identity = ObjectIdentifier(instance)
        tasks[identity] = Task { [renderer, reference, key, weak self] in
            await renderer.run(instance, reference: reference, key: key, document: { VisualDocument(html: try await document()) },
                channel: nil, open: { _ in Issue.record("Renderer fixture must not open links") },
                onPinChange: { [weak self] active in self?.pins[identity, default: []].append(active) })
        }
    }

    func stop(_ instance: HTMLVisualInstance) async {
        let task = tasks.removeValue(forKey: ObjectIdentifier(instance))
        task?.cancel()
        await task?.value
    }

    func close() async throws {
        window.close()
        let running = Array(tasks.values)
        tasks.removeAll()
        for task in running { task.cancel() }
        for task in running { await task.value }
        try await renderer.flush()
        try await cache.retire()
        try await Self.remove(directory)
    }

    @concurrent
    nonisolated private static func remove(_ directory: URL) async throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    @concurrent
    nonisolated private static func write(_ html: String, to url: URL) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(html.utf8).write(to: url)
    }
}

private struct RendererLifecycleView: View {
    let fixture: RendererLifecycleFixture

    var body: some View {
        VStack {
            ForEach(fixture.instances.indices, id: \.self) { index in
                let instance = fixture.instances[index]
                if let page = instance.page {
                    WebView(page).frame(width: fixture.widths[ObjectIdentifier(instance)] ?? 320, height: 100)
                }
            }
        }
    }
}

actor RendererHoldingAccess: HostFileAccess {
    private var reads: [HTMLVisualReference: (id: UUID, continuation: CheckedContinuation<HostFileLease, any Error>)] = [:]
    private var arrivals: [HTMLVisualReference: CheckedContinuation<Void, Never>] = [:]
    private(set) var cancelled: Set<HTMLVisualReference> = []

    func open(reference: HostFileReference, containingDirectory: String?, progress: @escaping @Sendable (HostFileProgress) -> Void) throws -> HostFileLease { throw HostFileError.unavailable }
    func openVisual(reference: HTMLVisualReference, progress: @escaping @Sendable (HostFileProgress) -> Void) async throws -> HostFileLease {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation {
                reads[reference] = (id, $0)
                arrivals.removeValue(forKey: reference)?.resume()
            }
        } onCancel: {
            Task { await self.cancel(reference, id: id) }
        }
    }
    func waitForRead(_ reference: HTMLVisualReference) async {
        if reads[reference] == nil { await withCheckedContinuation { arrivals[reference] = $0 } }
    }
    private func cancel(_ reference: HTMLVisualReference, id: UUID) {
        guard reads[reference]?.id == id, let read = reads.removeValue(forKey: reference) else { return }
        cancelled.insert(reference)
        read.continuation.resume(throwing: CancellationError())
    }
    func cachedCopy(for reference: HostFileReference) -> HostFileLease? { nil }
    func release(_ lease: HostFileLease) {}
}

actor RendererPageDeadline {
    private var pending: (id: UUID, continuation: CheckedContinuation<Void, any Error>)?
    private var arrival: CheckedContinuation<Void, Never>?

    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation {
                pending = (id, $0)
                arrival?.resume()
                arrival = nil
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }
    func waitUntilArmed() async {
        if pending == nil { await withCheckedContinuation { arrival = $0 } }
    }
    func fire() {
        let continuation = pending?.continuation
        pending = nil
        continuation?.resume()
    }
    private func cancel(_ id: UUID) {
        guard pending?.id == id else { return }
        let continuation = pending?.continuation
        pending = nil
        continuation?.resume(throwing: CancellationError())
    }
}

actor RendererCacheOnlyAccess: HostFileAccess {
    func open(reference: HostFileReference, containingDirectory: String?, progress: @escaping @Sendable (HostFileProgress) -> Void) throws -> HostFileLease { throw HostFileError.unavailable }
    func openVisual(reference: HTMLVisualReference, progress: @escaping @Sendable (HostFileProgress) -> Void) throws -> HostFileLease {
        throw HostFileError.unavailable
    }
    func cachedCopy(for reference: HostFileReference) -> HostFileLease? { nil }
    func release(_ lease: HostFileLease) {}
}
