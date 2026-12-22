import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
import WebKit
@testable import RemoteCoder

@Suite(.serialized)
@MainActor
struct HTMLVisualRendererTests: HTMLVisualRendererSuite {
    @Test(.timeLimit(.minutes(1)))
    func backgroundReadinessReportsUsableContextEdgesWithoutClearingNearDemand() async throws {
        try await withFixture { fixture in
            try await withPreparationHost(fixture) { host in
                let preparation = host.preparation
                var readinessEvents = 0
                preparation.onBackgroundPreparationReady = { readinessEvents += 1 }
                #expect(preparation.backgroundPreparationContext == nil)
                preparation.updateLayoutContext { $0.width = 320 }
                #expect(preparation.backgroundPreparationContext?.width == 320)
                #expect(readinessEvents == 1)
                preparation.updateNear(host.references, documents: host.source.documents)
                preparation.setActive(false, conservesEnergy: false)
                #expect(preparation.backgroundPreparationContext == nil)
                preparation.setActive(true, conservesEnergy: false)
                preparation.setActive(true, conservesEnergy: false)
                #expect(readinessEvents == 2)
                preparation.setActive(true, conservesEnergy: true)
                #expect(preparation.backgroundPreparationContext == nil)
                preparation.setActive(true, conservesEnergy: false)
                preparation.updateLayoutContext { $0.width = 360 }
                #expect(readinessEvents == 4)
                try await wait { host.references.allSatisfy(preparation.isPresentable) }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingBackgroundPreparationPreservesNearViewportPreparation() async throws {
        try await withFixture { fixture in
            try await withPreparationHost(fixture, access: RendererHoldingAccess()) { host in
                let preparation = host.preparation
                preparation.updateLayoutContext { $0.width = 320 }
                let held = try HTMLVisualReference.fixture("<body>held background</body>")
                let background = Task { await preparation.prepareInBackground([held], documents: host.source.documents) }
                try await wait { preparation.surface.instance != nil }
                preparation.updateNear(host.references, documents: host.source.documents)
                background.cancel()
                #expect(await background.value == .interrupted)
                try await wait { host.references.allSatisfy(preparation.isPresentable) }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func backgroundPreparationStoresEveryVisualAcrossChunksAndThenHasNothingLeft() async throws {
        let missing = try (0..<16).map { try HTMLVisualReference.fixture("<body>missing \($0)</body>") }
        try await withFixture { fixture in
            try await withPreparationHost(fixture) { host in
                host.preparation.updateLayoutContext { $0.width = 320 }
                let references = missing + host.references
                #expect(await host.preparation.prepareInBackground(references, documents: host.source.documents)
                    == .settled(stored: 1, unpreparable: 16))
                #expect(fixture.renderer.height(for: HTMLVisualLayoutKey(digest: host.references[0].digest, width: 320, theme: theme)) == 80)
                #expect(await host.preparation.prepareInBackground(references, documents: host.source.documents)
                    == .settled(stored: 1, unpreparable: 16))
                #expect(host.preparation.surface.instance == nil)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func backgroundPreparationPausesForInteractionAndResumesAfterInterruptions() async throws {
        let documents = (0..<5).map { "<body><div id='content' style='height:\(60 + $0)px'>\($0)</div></body>" }
        try await withFixture { fixture in
            try await withPreparationHost(fixture, documents: documents) { host in
                let preparation = host.preparation
                let references = host.references
                preparation.updateLayoutContext { $0.width = 320 }
                let start = { (subset: [HTMLVisualReference]) in
                    Task { await preparation.prepareInBackground(subset, documents: host.source.documents) }
                }

                let paused = start([references[0], references[1]])
                try await wait { preparation.surface.instance != nil }
                preparation.setInteracting(true)
                try await wait { preparation.surface.instance == nil }
                preparation.updateNear([references[4]], documents: host.source.documents)
                try await wait { preparation.isPresentable(references[4]) }
                #expect(fixture.renderer.height(for: HTMLVisualLayoutKey(digest: references[1].digest, width: 320, theme: theme)) == nil)
                preparation.setInteracting(false)
                #expect(await paused.value == .settled(stored: 2, unpreparable: 0))

                let switched = start([references[2]])
                try await wait { preparation.surface.instance != nil }
                preparation.cancelDemand()
                #expect(await switched.value == .interrupted)
                try await wait { preparation.surface.instance == nil }

                let conserved = start([references[2]])
                try await wait { preparation.surface.instance != nil }
                preparation.setActive(true, conservesEnergy: true)
                #expect(await conserved.value == .interrupted)
                try await wait { preparation.surface.instance == nil }
                preparation.setActive(true, conservesEnergy: false)

                let resized = start([references[3]])
                try await wait { preparation.surface.instance != nil }
                preparation.updateLayoutContext { $0.width = 360 }
                #expect(await resized.value == .interrupted)
                try await wait { preparation.surface.instance == nil }

                #expect(await preparation.prepareInBackground([references[3]], documents: host.source.documents)
                    == .settled(stored: 1, unpreparable: 0))
                #expect(fixture.renderer.height(for: HTMLVisualLayoutKey(digest: references[3].digest, width: 360, theme: theme)) != nil)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func capacityPressureLeavesPreparationIncompleteAndRetriesAfterPinsAreReleased() async throws {
        try await withFixture { fixture in
            let pinned = (0..<3).map { index in
                HTMLVisualLayoutKey(digest: String(format: "%064x", index + 400), width: 320, theme: theme)
            }
            for (index, key) in pinned.enumerated() {
                let captured = try await fixture.renderer.store(Data(repeating: UInt8(index), count: 8 << 20), for: key, height: 80)
                #expect(captured != nil)
            }
            fixture.renderer.pinRasters(Array(pinned.dropFirst()))
            defer { fixture.renderer.unpinRasters(Array(pinned.dropFirst())) }
            try await withPreparationHost(fixture) { host in
                let preparation = host.preparation
                preparation.updateLayoutContext { $0.width = 320 }
                fixture.renderer.pinRasters([pinned[0]])
                do {
                    defer { fixture.renderer.unpinRasters([pinned[0]]) }
                    #expect(await preparation.prepareInBackground(host.references, documents: host.source.documents)
                        == .incomplete(missing: 1))
                }
                #expect(await preparation.prepareInBackground(host.references, documents: host.source.documents)
                    == .settled(stored: 1, unpreparable: 0))
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), .enabled { await MainActor.run { UIDevice.current.userInterfaceIdiom == .phone } })
    func occurrenceVisibilityGatesFirstAdmissionWhileNearPreparationAndAdmittedStateSurvive() async throws {
        try await withFixture { fixture in
            let html = "<body style='margin:0'><div style='height:80px'><input id='input'><span id='selection'>Retained selection</span></div></body>"
            let reference = try HTMLVisualReference.fixture(html)
            let scroll = InlineOccurrenceFixture()
            scroll.visibility.setVisibleRowIDs(["same-message"])
            try await withInlineVisual(fixture, html: html, visibility: scroll.visibility, captureAllowed: false, content: { source in
                InlineOccurrenceView(fixture: scroll, url: reference.url).overlay { preparationHost(source) }
            }) { source, view in
                try await wait { source.preparation.layoutContext.displayScale != nil && scroll.scroll != nil }
                source.preparation.updateLayoutContext { $0.width = 320 }
                let key = HTMLVisualLayoutKey(digest: reference.digest, width: 320, theme: theme)
                source.preparation.updateNear([reference], documents: source.documents)
                try await wait {
                    source.preparation.isPresentable(reference) && source.preparation.surface.instance == nil
                        && webViews(in: view).isEmpty
                        && scroll.instance.admissionDemand?.occurrenceVisible == false
                }
                #expect(fixture.renderer.height(for: key) == 80)
                #expect(scroll.instance.admissionDemand?.active == false)
                #expect(scroll.instance.requestID == nil)

                scroll.scroll?("visual")
                try await wait {
                    webViews(in: view).first?.bounds.height == 80
                        && webViews(in: view).first.map { effectiveOpacity(of: $0) > 0.99 } == true
                }
                let original = try #require(webViews(in: view).first)
                let viewport = try #require(transcriptScrollView(in: view))
                _ = try await original.evaluateJavaScript("document.getElementById('input').value='Retained form';window.retainedToken='retained';")
                scroll.scroll?("top")
                try await wait {
                    !original.convert(original.bounds, to: viewport).intersects(viewport.bounds)
                        && scroll.instance.admissionDemand?.occurrenceVisible == false
                }
                #expect(scroll.instance.admissionDemand?.active == true)
                #expect(webViews(in: view).first === original)
                #expect(try await original.evaluateJavaScript("document.getElementById('input').value") as? String == "Retained form")
                #expect(try await original.evaluateJavaScript("window.retainedToken") as? String == "retained")

                scroll.width = 670
                scroll.scroll?("visual")
                try await wait { original.bounds.width == 670 && original.convert(original.bounds, to: viewport).intersects(viewport.bounds) }
                #expect(webViews(in: view).first === original)
                #expect(try await original.evaluateJavaScript("document.getElementById('input').value") as? String == "Retained form")
                #expect(try await original.evaluateJavaScript("window.retainedToken") as? String == "retained")
                scroll.visibility.setVisibleRowIDs([])
                try await wait { webViews(in: view).isEmpty }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func instantRequestInCompactTranscriptAdmitsAndPreservesLiveVisualWithoutScrollAnimation() async throws {
        try await withFixture { fixture in
            let item = ChatStreamItem.visual(VisualRow(title: "Compact visual", turnID: "turn",
                version: VisualVersion(reference: fixture.reference, itemID: "publication"), placement: .latest))
            let conversationID = UUID()
            let snapshot = ConversationSnapshot(conversationID: conversationID, ownerID: conversationID,
                threadID: "compact-visual", revision: 1, messages: [], timelines: [], stream: TranscriptStream([item]),
                lastTurnCompletedAt: nil, presentationRows: TranscriptPresentationRows(rowIDs: [item.id]))
            let transcript = CompactVisualTranscriptFixture(snapshot: snapshot)
            defer { transcript.renderedMessages.retire() }
            try await withInlineVisual(fixture, content: { _ in CompactVisualTranscriptView(fixture: transcript) }) { _, view in
                transcript.showsContent = true
                try await wait { webViews(in: view).first.map { $0.bounds.height == 80 && effectiveOpacity(of: $0) > 0.99 } == true }
                let original = try #require(webViews(in: view).first)
                _ = try await original.evaluateJavaScript("window.instantRequestToken='retained';")
                #expect(transcript.readingPosition.isFollowingLatest)
                transcript.request = TranscriptRowRequest(rowID: item.id, anchor: .top, motion: .instant)
                try await wait {
                    transcript.readingPosition.capture(scope: transcript.readingScope)
                    return !transcript.readingPosition.isFollowingLatest && transcript.readingPosition.anchor?.rowID == item.id
                }
                #expect(webViews(in: view) == [original])
                #expect(original.window != nil && original.bounds.height == 80)
                #expect(try await original.evaluateJavaScript("window.instantRequestToken") as? String == "retained")
            }
        }
    }

    private func transcriptScrollView(in view: UIView) -> UIScrollView? {
        if view is WKWebView { return nil }
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews {
            if let scroll = transcriptScrollView(in: child) { return scroll }
        }
        return nil
    }
}

@MainActor
@Observable
private final class InlineOccurrenceFixture {
    let visibility = TranscriptVisibility()
    let instance = HTMLVisualInstance(surface: .inline)
    var width: CGFloat = 320
    @ObservationIgnored var scroll: ((String) -> Void)?
}

private struct InlineOccurrenceView: View {
    let fixture: InlineOccurrenceFixture
    let url: URL

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 1_200).id("top")
                    HTMLVisualInline(url: url, title: "Occurrence", instance: fixture.instance)
                        .environment(\.transcriptRowVisibility,
                            TranscriptRowVisibility(rowID: "same-message", visibility: fixture.visibility))
                        .id("visual")
                    Color.clear.frame(height: 1_200)
                }
                .frame(width: fixture.width)
            }
            .frame(width: fixture.width, height: 240)
            .onAppear { fixture.scroll = { proxy.scrollTo($0, anchor: .top) } }
            .onDisappear { fixture.scroll = nil }
        }
        .dynamicTypeSize(.accessibility3)
    }
}

@MainActor
@Observable
private final class CompactVisualTranscriptFixture {
    let snapshot: ConversationSnapshot
    let readingPosition = TranscriptReadingPosition()
    let rowPresentations = TranscriptRowPresentations()
    let readingScope = UUID()
    let renderedMessages = RenderedMessageStore()
    var showsContent = false
    var request: TranscriptRowRequest?

    init(snapshot: ConversationSnapshot) {
        self.snapshot = snapshot
        rowPresentations.prepareSource(snapshot, readingPosition: readingPosition)
    }
}

private struct CompactVisualTranscriptView: View {
    let fixture: CompactVisualTranscriptFixture

    var body: some View {
        ChatTranscriptView(conversation: nil, stream: fixture.showsContent ? fixture.snapshot.stream : .empty,
            readingPosition: fixture.readingPosition, rowPresentations: fixture.rowPresentations,
            readingScope: fixture.readingScope, retainedSurfaces: nil, renderedMessages: fixture.renderedMessages,
            forkBoundaries: [:], editBases: [:], scrollToRow: fixture.request, onFork: { _ in },
            onEditAsFork: { _ in }, countChanges: nil,
            deliveryActions: MessageDeliveryActions(sendNow: nil, edit: { _ in }, remove: { _ in }),
            onToggleTimeline: { _ in }, questionCard: { _ in EmptyView() }, onBackgroundTap: {},
            historyEdgeStatus: [:], canPrefetchOlderHistory: false, canLoadHistory: true, onLoadHistory: { _ in nil }, onShowLatest: {},
            onFirstContent: {}, bottomBar: Optional<EmptyView>.none)
    }
}
