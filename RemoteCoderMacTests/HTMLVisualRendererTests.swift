import Foundation
import Observation
import SwiftUI
import Testing
import WebKit
@testable import RemoteCoder

@Suite(.serialized)
@MainActor
struct HTMLVisualRendererTests: HTMLVisualRendererSuite {
    @Test
    func persistedImageRestoresCanonicalSnapshotAfterTurnover() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let cache = HTMLVisualPresentationCache(directory: directory, clock: ContinuousClock())
        let key = HTMLVisualLayoutKey(digest: String(repeating: "a", count: 64), width: 320, theme: theme)
        let bytes = Data([1, 2, 3])
        _ = try await cache.store(key, height: 80, image: bytes)
        let renderer = HTMLVisualRenderer(cache: cache, webContent: HTMLVisualWebContent())
        await renderer.load()
        #expect(renderer.hasStoredSnapshot(for: key))
        #expect(renderer.height(for: key) == 80)
        let evicted = renderer.snapshot(for: key)
        for width in 321...832 {
            _ = renderer.snapshot(for: HTMLVisualLayoutKey(digest: key.digest, width: width, theme: theme))
        }
        let restored = await renderer.restoreImage(for: key)
        #expect(restored !== evicted)
        #expect(restored === renderer.snapshot(for: key))
        #expect(restored.image == bytes)
        #expect(restored.height == 80)
        try await cache.retire()
        try FileManager.default.removeItem(at: directory)
    }

    @Test(.timeLimit(.minutes(1)))
    func inlineMotionPreservesDocumentAndPinsAndDefersNewAdmissions() async throws {
        try await withFixture { fixture in
            let html = "<body><div style='height:80px'><input id='input'><span>Motion content</span></div><script>window.loads=(window.loads||0)+1;</script></body>"
            let reference = try HTMLVisualReference.fixture(html)
            let motion = InlineMotionFixture()
            motion.visibility.setVisibleRowIDs(["first"])
            try await withInlineVisual(fixture, html: html, visibility: motion.visibility, content: { _ in
                InlineMotionView(fixture: motion, url: reference.url).frame(width: 320)
            }) { _, view in
                let key = HTMLVisualLayoutKey(digest: reference.digest, width: 320, theme: theme)
                try await wait {
                    guard let page = webViews(in: view).first else { return false }
                    return page.bounds.height == 80 && effectiveOpacity(of: page) > 0.99
                        && fixture.renderer.snapshot(for: key).image != nil
                }
                let original = try #require(webViews(in: view).first)
                let originalBounds = original.bounds
                _ = try await original.evaluateJavaScript("document.getElementById('input').value='Retained input';window.motionToken='retained';")

                motion.visibility.setScrollPhase(.tracking)
                try await wait { motion.observedScrolling == true && motion.observedMoving == false }
                #expect(webViews(in: view).first === original)
                #expect(effectiveOpacity(of: original) > 0.99)

                motion.visibility.setVisibleRowIDs(["first", "second"])
                motion.showSecond = true
                try await wait { motion.second.admissionDemand?.rowVisible == true }
                #expect(motion.second.admissionDemand?.active == false && motion.second.requestID == nil)

                motion.visibility.setScrollPhase(.decelerating)
                try await wait { motion.observedMoving == true && effectiveOpacity(of: original) == 0 }
                #expect(original.window != nil)
                #expect(original.bounds == originalBounds)
                #expect(try await original.evaluateJavaScript("window.motionToken") as? String == "retained")
                #expect(motion.second.admissionDemand?.active == false && motion.second.requestID == nil)

                motion.visibility.setScrollPhase(.idle)
                try await wait { webViews(in: view).count == 2 && effectiveOpacity(of: original) > 0.99 }
                #expect(webViews(in: view).contains { $0 === original })
                #expect(try await original.evaluateJavaScript("document.getElementById('input').value") as? String == "Retained input")

                _ = try await original.evaluateJavaScript("document.getElementById('input').focus();")
                try await wait { motion.first.pinned }
                motion.visibility.setScrollPhase(.decelerating)
                try await wait { motion.observedMoving == true && effectiveOpacity(of: original) > 0.99 }
                #expect(original.bounds == originalBounds)
                #expect(try await original.evaluateJavaScript("document.activeElement.id") as? String == "input")

                _ = try await original.evaluateJavaScript("document.getElementById('input').blur();")
                try await wait { !motion.first.pinned && effectiveOpacity(of: original) == 0 }
                motion.visibility.setScrollPhase(.idle)
                try await wait { effectiveOpacity(of: original) > 0.99 }
                #expect(webViews(in: view).contains { $0 === original })
                #expect(try await original.evaluateJavaScript("window.motionToken") as? String == "retained")
                #expect(try await original.evaluateJavaScript("window.loads") as? Int == 1)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func preparationMakesAVisualPresentableBeforeItMountsAndReleasesItsPage() async throws {
        try await withFixture { fixture in
            try await withPreparationHost(fixture) { host in
                let reference = host.references[0]
                host.preparation.updateLayoutContext { $0.width = 320 }
                let key = HTMLVisualLayoutKey(digest: reference.digest, width: 320, theme: theme)
                let preparation = Task {
                    await host.preparation.awaitPresentable([reference], documents: host.source.documents, atMost: .seconds(8))
                }
                try await wait { host.preparation.surface.instance?.page != nil }
                weak let page = host.preparation.surface.instance?.page
                #expect(await preparation.value)
                let prepared = try #require(fixture.renderer.presentableRaster(for: key, displayScale: 3))
                #expect(prepared.raster.displayHeight == 80)
                #expect(fixture.renderer.height(for: key) == 80)
                try await wait { webViews(in: host.view).isEmpty && page == nil }
                #expect(await !host.preparation.awaitPresentable([reference], documents: host.source.documents,
                                                                atMost: .seconds(1)))
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func preparationInterruptedByAWidthChangeEndsPresentableAtTheNewWidth() async throws {
        try await withFixture { fixture in
            let deadline = RendererPageDeadline()
            let preparation = HTMLVisualPreparation(renderer: fixture.renderer, pageDeadline: { try await deadline.wait() })
            try await withPreparationHost(fixture, preparation: preparation) { host in
                let reference = host.references[0]
                host.preparation.updateLayoutContext { $0.width = 320 }
                let opening = Task {
                    await host.preparation.awaitPresentable([reference], documents: host.source.documents, atMost: .seconds(3_600))
                }
                try await wait { webViews(in: host.view).count == 1 }
                host.preparation.updateLayoutContext { $0.width = 400 }
                let key = HTMLVisualLayoutKey(digest: reference.digest, width: 400, theme: theme)
                _ = await opening.value
                #expect(fixture.renderer.presentableRaster(for: key, displayScale: 3) != nil)
                #expect(fixture.renderer.height(for: key) == 80)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aVisualThatCannotBePreparedNoLongerHoldsReadinessWaits() async throws {
        try await withFixture { fixture in
            try await withPreparationHost(fixture) { host in
                host.preparation.updateLayoutContext { $0.width = 320 }
                let url = try #require(URL(string: "rc-visual:\(String(repeating: "a", count: 64))"))
                let unavailable = try #require(HTMLVisualReference(url: url))
                #expect(await host.preparation.awaitPresentable([unavailable], documents: host.source.documents,
                                                               atMost: .seconds(8)))
                #expect(await !host.preparation.awaitPresentable([unavailable], documents: host.source.documents,
                                                                atMost: .seconds(8)))
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func eachWindowPreparesOnItsOwnPageAndAPreparationRendersInOneHost() async throws {
        try await withFixture { fixture in
            try await withPreparationHost(fixture) { first in
                let reference = first.references[0]
                let documents = first.source.documents
                let second = HTMLVisualSource(hostID: first.source.hostID, documents: documents, renderer: fixture.renderer,
                    preparation: HTMLVisualPreparation(renderer: fixture.renderer))
                let secondWindow = try HostedWindow.forWebViews()
                let duplicateWindow = try HostedWindow.forWebViews()
                let secondHost = PlatformHostingController(rootView: preparationHost(second))
                let duplicateHost = PlatformHostingController(rootView: preparationHost(first.source))
                secondWindow.show(secondHost)
                duplicateWindow.show(duplicateHost)
                defer {
                    secondWindow.close()
                    duplicateWindow.close()
                }
                try await wait { second.preparation.layoutContext.displayScale != nil }

                first.preparation.updateLayoutContext { $0.width = 320 }
                second.preparation.updateLayoutContext { $0.width = 400 }
                let firstWait = Task { await first.preparation.awaitPresentable([reference], documents: documents, atMost: .seconds(8)) }
                try await wait { webViews(in: first.view).count == 1 }
                #expect(webViews(in: duplicateHost.view).isEmpty)
                let secondWait = Task { await second.preparation.awaitPresentable([reference], documents: documents, atMost: .seconds(8)) }
                try await wait { webViews(in: secondHost.view).count == 1 }
                _ = await (firstWait.value, secondWait.value)
                #expect(first.preparation.isPresentable(reference) && second.preparation.isPresentable(reference))
                #expect(fixture.renderer.height(for: HTMLVisualLayoutKey(digest: reference.digest, width: 320, theme: theme)) == 80)
                #expect(fixture.renderer.height(for: HTMLVisualLayoutKey(digest: reference.digest, width: 400, theme: theme)) == 80)

                first.preparation.updateLayoutContext { $0.width = 360 }
                second.preparation.updateLayoutContext { $0.width = 440 }
                let continuing = Task { await first.preparation.awaitPresentable([reference], documents: documents, atMost: .seconds(8)) }
                let stopped = Task { await second.preparation.awaitPresentable([reference], documents: documents, atMost: .seconds(3_600)) }
                try await wait { second.preparation.surface.instance != nil }
                second.preparation.setActive(false, conservesEnergy: false)
                #expect(await stopped.value)
                #expect(await continuing.value)
                #expect(first.preparation.isPresentable(reference))
                second.preparation.setActive(true, conservesEnergy: false)
                await second.preparation.awaitPresentable([reference], documents: documents, atMost: .seconds(8))
                #expect(second.preparation.isPresentable(reference))
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingDemandEndsWaitsAndReleasesThePreparationPage() async throws {
        try await withFixture { fixture in
            let held = try HTMLVisualReference.fixture("<body>held</body>")
            try await withPreparationHost(fixture, documents: [], access: RendererHoldingAccess()) { host in
                host.preparation.updateLayoutContext { $0.width = 320 }
                let waiting = Task {
                    await host.preparation.awaitPresentable([held], documents: host.source.documents, atMost: .seconds(3_600))
                }
                try await wait { host.preparation.surface.instance != nil }
                host.preparation.cancelDemand()
                #expect(await waiting.value)
                try await wait { host.preparation.surface.instance == nil }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func repeatedWarmDemandDoesNotDisplaceADistinctVisualAndNeverDecodes() async throws {
        let other = "<body><div id='content' style='height:120px'>Other</div></body>"
        try await withFixture { fixture in
            try await withPreparationHost(fixture, documents: [html, other]) { host in
                host.preparation.updateLayoutContext { $0.width = 320 }
                let (repeated, distinct) = (host.references[0], host.references[1])
                host.preparation.warm(Array(repeating: repeated, count: 40) + [distinct], documents: host.source.documents)
                try await wait {
                    fixture.renderer.height(for: HTMLVisualLayoutKey(digest: distinct.digest, width: 320, theme: theme)) == 120
                }
                #expect(!host.preparation.isPresentable(distinct))
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func energyConservationPreparesAwaitedVisualsButNotSpeculativeOnes() async throws {
        let measured = "<body><div id='content' style='height:100px'>Measured</div></body>"
        let other = "<body><div id='content' style='height:120px'>Other</div></body>"
        let conserving = AppEnergyPolicy(isLowPowerModeEnabled: true, thermalState: .nominal)
        try await withFixture { fixture in
            try await withPreparationHost(fixture, documents: [html, measured, other], energyPolicy: conserving) { host in
                let (required, geometry, speculative) = (host.references[0], host.references[1], host.references[2])
                let height = { (reference: HTMLVisualReference) in
                    fixture.renderer.height(for: HTMLVisualLayoutKey(digest: reference.digest, width: 320, theme: theme))
                }
                host.preparation.updateLayoutContext { $0.width = 320 }
                host.preparation.warm([speculative], documents: host.source.documents)
                #expect(host.preparation.surface.instance == nil)
                await host.preparation.awaitPresentable([required], documents: host.source.documents, atMost: .seconds(8))
                #expect(host.preparation.isPresentable(required))
                await host.preparation.awaitMeasured([geometry], documents: host.source.documents, atMost: .seconds(8))
                #expect(height(geometry) == 100)
                #expect(!host.preparation.isPresentable(geometry))
                #expect(height(speculative) == nil)
                let (live, waiting) = (fixture.start(), fixture.start())
                try await wait { live.status == .live && waiting.waiting }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aLongVisualBecomesPresentableAtAReadableScaleWithinTheRetainedBudget() async throws {
        let long = "<body style='margin:0'><div id='content' style='height:7000px'>Long</div></body>"
        try await withFixture { fixture in
            try await withPreparationHost(fixture, documents: [long]) { host in
                let reference = host.references[0]
                host.preparation.updateLayoutContext { $0.width = 402 }
                await host.preparation.awaitPresentable([reference], documents: host.source.documents, atMost: .seconds(8))
                let key = HTMLVisualLayoutKey(digest: reference.digest, width: 402, theme: theme)
                let prepared = try #require(fixture.renderer.presentableRaster(for: key, displayScale: 3))
                let reservation = prepared.raster.reservation
                #expect(prepared.raster.displayHeight == HTMLVisualInlineHeight.maximumPoints)
                #expect(reservation.width * reservation.height <= HTMLVisualRasterBudget.maximumImagePixels)
                #expect(Double(reservation.width) >= 402 * 1.8)
                #expect(Double(reservation.height) >= HTMLVisualInlineHeight.maximumPoints * 1.8)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func longVisualDemandFitsTheBudgetNearestFirstAndNeverEvictsHeldRasters() async throws {
        let documents = ["A", "B", "C", "D", "E"].map { "<body>Long \($0)</body>" }
        try await withFixture { fixture in
            try await withPreparationHost(fixture, documents: documents) { host in
                host.preparation.updateLayoutContext { $0.width = 402 }
                let references = host.references
                let pdf = try Self.filledPDF(width: 402, height: 6_000)
                for reference in references {
                    _ = try await fixture.renderer.store(pdf, for: HTMLVisualLayoutKey(digest: reference.digest, width: 402, theme: theme),
                        height: 6_000)
                }
                let presentable = { (index: Int) in host.preparation.isPresentable(references[index]) }
                let raster = { (index: Int) in
                    fixture.renderer.presentableRaster(for: HTMLVisualLayoutKey(digest: references[index].digest, width: 402,
                        theme: theme), displayScale: 3)
                }

                await host.preparation.awaitPresentable(references, documents: host.source.documents, atMost: .seconds(30))
                #expect((0..<5).map(presentable) == [true, true, true, false, false])

                var held = [raster(0), raster(1)]
                host.preparation.updateNear(Array(references[2...]), documents: host.source.documents)
                try await wait { presentable(3) }
                await host.preparation.awaitPresentable([references[4]], documents: host.source.documents, atMost: .seconds(8))
                #expect(!presentable(4))
                #expect(raster(0) != nil && raster(1) != nil)

                held.removeAll()
                host.preparation.updateNear(Array(references[2...]), documents: host.source.documents)
                try await wait { presentable(4) }
                #expect((2..<5).allSatisfy(presentable))
                #expect(!presentable(0) || !presentable(1))
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func rasterRetentionKeepsTheNewestRevisionAndRetainsNothingForCancelledWork() async throws {
        try await withFixture { fixture in
            let key = HTMLVisualLayoutKey(digest: fixture.reference.digest, width: 320, theme: theme)
            let pdf = try Self.filledPDF(width: 320, height: 80)
            let older = try #require(HTMLVisualCapturedImage(data: pdf, key: key, revision: 1))
            let newer = try #require(HTMLVisualCapturedImage(data: pdf, key: key, revision: 2))
            #expect(await fixture.renderer.preparedRaster(for: newer, displayScale: 2) != nil)
            #expect(await fixture.renderer.preparedRaster(for: older, displayScale: 2) != nil)
            #expect(fixture.renderer.presentableRaster(for: newer, displayScale: 2) != nil)
            #expect(fixture.renderer.presentableRaster(for: older, displayScale: 2) == nil)

            let latest = try #require(HTMLVisualCapturedImage(data: pdf, key: key, revision: 3))
            let cancelled = Task { await fixture.renderer.preparedRaster(for: latest, displayScale: 2) }
            cancelled.cancel()
            #expect(await cancelled.value == nil)
            #expect(fixture.renderer.presentableRaster(for: latest, displayScale: 2) == nil)
            #expect(fixture.renderer.presentableRaster(for: newer, displayScale: 2) != nil)
        }
    }

    @Test
    func memoryPressureReleasesOnlyUnusedRasters() async throws {
        try await withFixture { fixture in
            let pdf = try Self.filledPDF(width: 320, height: 1_000)
            let keys = (320...322).map { HTMLVisualLayoutKey(digest: fixture.reference.digest, width: $0, theme: theme) }
            var held: HTMLVisualPreparedRaster?
            weak var unused: HTMLVisualPreparedRaster?
            for (index, key) in keys.enumerated() {
                let capture = try #require(HTMLVisualCapturedImage(data: pdf, key: key, revision: 1))
                let prepared = try #require(await fixture.renderer.preparedRaster(for: capture, displayScale: 2))
                if index == 0 { held = prepared }
                if index == 2 { unused = prepared }
            }
            fixture.renderer.pinRasters([keys[1]])
            #expect(unused != nil)
            fixture.renderer.releaseReusableCaches()
            #expect(unused == nil)
            #expect(fixture.renderer.presentableRaster(for: keys[0], displayScale: 2) === held)
            #expect(fixture.renderer.presentableRaster(for: keys[1], displayScale: 2) != nil)
            held = nil
            fixture.renderer.unpinRasters([keys[1]])
            fixture.renderer.releaseReusableCaches()
            #expect(keys.allSatisfy { fixture.renderer.presentableRaster(for: $0, displayScale: 2) == nil })
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func sharpRastersBeatTheBaseScaleWithinOneBoundedBudget() async throws {
        try await withFixture { fixture in
            let key = HTMLVisualLayoutKey(digest: fixture.reference.digest, width: 390, theme: theme)
            let capture = try #require(HTMLVisualCapturedImage(data: try Self.filledPDF(width: 390, height: 6_000), key: key, revision: 1))
            let base = try #require(await fixture.renderer.preparedRaster(for: capture, displayScale: 3))
            #expect(base.raster.reservation.scale < 2)

            var sharp = await fixture.renderer.sharpRaster(for: base, capture: capture, displayScale: 3)
            #expect(sharp?.sharpens(base) == true)
            #expect((sharp?.raster.reservation.scale ?? 0) > 2.6)
            #expect(sharp?.raster.displayHeight == 6_000)
            #expect(await fixture.renderer.sharpRaster(for: base, capture: capture, displayScale: 3) === sharp)

            let otherKey = HTMLVisualLayoutKey(digest: fixture.reference.digest, width: 391, theme: theme)
            let other = try #require(HTMLVisualCapturedImage(data: try Self.filledPDF(width: 391, height: 6_000), key: otherKey, revision: 2))
            let otherBase = try #require(await fixture.renderer.preparedRaster(for: other, displayScale: 3))
            #expect(await fixture.renderer.sharpRaster(for: otherBase, capture: other, displayScale: 3) == nil)
            sharp = nil
            #expect(await fixture.renderer.sharpRaster(for: otherBase, capture: other, displayScale: 3) != nil)

            #expect(await fixture.renderer.sharpRaster(for: base, capture: nil, displayScale: 3) == nil)
            let cancelled = Task.immediate { await fixture.renderer.sharpRaster(for: base, capture: capture, displayScale: 3) }
            cancelled.cancel()
            let replacement = await fixture.renderer.sharpRaster(for: base, capture: capture, displayScale: 3)
            #expect(await cancelled.value == nil)
            #expect(replacement?.sharpens(base) == true)
            let full = try #require(await fixture.renderer.preparedRaster(for: capture, displayScale: 1))
            #expect(await fixture.renderer.sharpRaster(for: full, capture: capture, displayScale: 1) == nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aNewerStoredCaptureStaysVisibleUntilPreparationReplacesItsRaster() async throws {
        try await withFixture { fixture in
            try await withPreparationHost(fixture) { host in
                let reference = host.references[0]
                let documents = host.source.documents
                let key = HTMLVisualLayoutKey(digest: reference.digest, width: 320, theme: theme)
                host.preparation.updateLayoutContext { $0.width = 320 }
                await host.preparation.awaitPresentable([reference], documents: documents, atMost: .seconds(8))
                let captured = try #require(fixture.renderer.presentableRaster(for: key, displayScale: 3))
                let pdf = try Self.filledPDF(width: 320, height: 80)
                let newer = try #require(await fixture.renderer.store(pdf, for: key, height: 80))
                #expect(fixture.renderer.presentableRaster(for: key, displayScale: 3) === captured)
                #expect(!host.preparation.isPresentable(reference))
                host.preparation.updateNear([reference], documents: documents)
                try await wait { host.preparation.isPresentable(reference) }
                let near = try #require(fixture.renderer.presentableRaster(for: key, displayScale: 3))
                #expect(near.revision == newer.revision)

                let latest = try #require(await fixture.renderer.store(pdf, for: key, height: 80))
                await host.preparation.awaitPresentable([reference], documents: documents, atMost: .seconds(8))
                let opened = try #require(fixture.renderer.currentRaster(for: key, displayScale: 3))
                #expect(opened.revision == latest.revision)
            }
        }
    }

    @Test func oversizedSnapshotIsRejectedBeforeEitherCacheAcceptsIt() async throws {
        try await withFixture { fixture in
            let key = HTMLVisualLayoutKey(digest: fixture.reference.digest, width: 320, theme: theme)
            let captured = try await fixture.renderer.store(Data(count: HTMLVisualCapturedImage.maximumBytes + 1), for: key, height: 80)
            #expect(captured == nil)
            #expect(!fixture.renderer.hasStoredSnapshot(for: key))
            try await fixture.renderer.flush()
            let cold = HTMLVisualPresentationCache(directory: fixture.directory.appending(path: "presentations"), clock: ContinuousClock())
            #expect(try await cold.load().entries[key] == nil)
            try await cold.retire()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func consecutiveTimeoutsReleaseAdmissionWithoutPublishingLate() async throws {
        let access = RendererHoldingAccess()
        let deadline = RendererPageDeadline()
        let held = try (0..<4).map { try HTMLVisualReference.fixture("<body>held \($0)</body>") }
        try await withFixture { fixture in
            let preparation = HTMLVisualPreparation(renderer: fixture.renderer, pageDeadline: { try await deadline.wait() })
            try await withPreparationHost(fixture, access: access, preparation: preparation) { host in
                preparation.updateLayoutContext { $0.width = 320 }
                for reference in held {
                    let attempt = Task {
                        await preparation.awaitMeasured([reference], documents: host.source.documents, atMost: .seconds(3_600))
                    }
                    await access.waitForRead(reference)
                    let instance = try #require(preparation.surface.instance)
                    try #require(instance.requestID != nil)
                    await deadline.waitUntilArmed()
                    await deadline.fire()
                    #expect(await attempt.value)
                    #expect(instance.requestID == nil && instance.page == nil && instance.activity == nil)
                    #expect(preparation.surface.instance == nil)
                    #expect(await access.cancelled.contains(reference))
                }
                let healthy = try #require(host.references.first)
                #expect(await preparation.awaitMeasured([healthy], documents: host.source.documents, atMost: .seconds(3_600)))
                #expect(fixture.renderer.height(for: HTMLVisualLayoutKey(digest: healthy.digest, width: 320, theme: theme)) == 80)
                for reference in held {
                    let key = HTMLVisualLayoutKey(digest: reference.digest, width: 320, theme: theme)
                    #expect(fixture.renderer.height(for: key) == nil && !fixture.renderer.hasStoredSnapshot(for: key))
                }
                #expect(await access.cancelled == Set(held))
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func inlineSuspensionPreservesRowHeight() async throws {
        try await withFixture { fixture in
            let visibility = TranscriptVisibility()
            visibility.setVisibleRowIDs(["visual"])
            let geometry = InlineGeometryFixture()
            try await withInlineVisual(fixture, visibility: visibility, content: { _ in
                ScrollView {
                    HTMLVisualInline(url: fixture.reference.url, title: "Height continuity")
                        .frame(width: 320)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { geometry.height = $0 }
                }
                .environment(\.transcriptRowVisibility, TranscriptRowVisibility(rowID: "visual", visibility: visibility))
            }) { _, view in
                let key = HTMLVisualLayoutKey(digest: fixture.reference.digest, width: 320, theme: theme)
                try await wait {
                    webViews(in: view).first?.bounds.height == 80 && geometry.height == 80
                        && fixture.renderer.snapshot(for: key).image != nil
                }
                let liveHeight = geometry.height
                #expect(liveHeight == 80)
                visibility.setVisibleRowIDs([])
                try await wait { webViews(in: view).isEmpty }
                #expect(abs(geometry.height - liveHeight) < 1)
                visibility.setVisibleRowIDs(["visual"])
                try await wait { webViews(in: view).first?.bounds.height == 80 }
                #expect(abs(geometry.height - liveHeight) < 1)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func identicalOccurrencesKeepTheirOwnCapturedPixelsWhenOtherOccurrenceCapturesLast() async throws {
        try await withFixture { fixture in
            let first = fixture.start()
            let second = fixture.start()
            fixture.renderer.setCaptureAllowed(first, true)
            fixture.renderer.setCaptureAllowed(second, true)
            try await wait { first.capturedImage != nil && second.capturedImage != nil }
            let firstPage = try #require(first.page)
            let secondPage = try #require(second.page)
            let firstInitialID = first.capturedImage?.id
            _ = try await firstPage.callJavaScript(Self.restyle("height:240px;background:rgb(255,0,0)"), contentWorld: .page)
            try await wait { first.capturedImage != nil && first.capturedImage?.id != firstInitialID }
            let redCapture = try #require(first.capturedImage)
            let redPixel = try await Self.centerPixel(redCapture.data)
            #expect(redPixel.red > 240 && redPixel.green < 15 && redPixel.blue < 15)
            #expect(first.height == 240 && second.height == 80)

            let secondInitialID = second.capturedImage?.id
            _ = try await secondPage.callJavaScript(Self.restyle("height:40px;background:rgb(0,0,255)"), contentWorld: .page)
            try await wait { second.capturedImage != nil && second.capturedImage?.id != secondInitialID }
            let blueCapture = try #require(second.capturedImage)
            let bluePixel = try await Self.centerPixel(blueCapture.data)
            #expect(bluePixel.red < 15 && bluePixel.green < 15 && bluePixel.blue > 240)
            #expect(first.height == 240 && second.height == 40)
            #expect(first.capturedImage?.id == redCapture.id)
            #expect(first.capturedImage?.data == redCapture.data)
            #expect(redCapture.data != blueCapture.data)
            #expect(first.snapshot === second.snapshot)
            #expect(first.snapshot?.image == blueCapture.data)
            let firstAfterSecond = try await Self.centerPixel(try #require(first.capturedImage?.data))
            #expect(firstAfterSecond.red > 240 && firstAfterSecond.blue < 15)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func widthChangeCapturesKeepTheirKeysPixelsAndDocumentStateIsolated() async throws {
        try await withFixture { fixture in
            let first = fixture.start()
            try await wait { first.status == .live && first.measured }
            let controller = try #require(fixture.controller)
            let firstPage = try #require(first.page)
            _ = try await firstPage.callJavaScript("window.resizeToken='retained';window.resizeLoads=(window.resizeLoads||0)+1;"
                + Self.restyle("background:rgb(255,0,0)") + Self.restyle("background:rgb(0,0,255)", media: "(min-width:480px)"),
                contentWorld: .page)
            fixture.renderer.setCaptureAllowed(first, true)
            try await wait { first.capturedImage != nil }
            let narrowKey = HTMLVisualLayoutKey(digest: fixture.reference.digest, width: 320, theme: theme)
            let wideKey = HTMLVisualLayoutKey(digest: fixture.reference.digest, width: 640, theme: theme)
            let narrowCapture = try #require(first.capturedImage)
            #expect(narrowCapture.key == narrowKey)
            let narrowPixel = try await Self.centerPixel(narrowCapture.data)
            #expect(narrowPixel.red > 240 && narrowPixel.green < 15 && narrowPixel.blue < 15)

            fixture.renderer.setCaptureAllowed(first, false)
            fixture.renderer.beginResize(first)
            fixture.widths[ObjectIdentifier(first)] = 640
            try await wait { webViews(in: controller.view).contains { abs($0.bounds.width - 640) < 1 } }
            fixture.renderer.finishResize(first, key: wideKey)
            #expect(first.capturedImage == nil)
            fixture.renderer.setCaptureAllowed(first, true)
            try await wait { first.capturedImage?.key == wideKey }
            let wideCapture = try #require(first.capturedImage)
            let widePixel = try await Self.centerPixel(wideCapture.data)
            #expect(widePixel.red < 15 && widePixel.green < 15 && widePixel.blue > 240)
            #expect(first.page === firstPage)

            fixture.renderer.setCaptureAllowed(first, false)
            fixture.renderer.beginResize(first)
            fixture.widths[ObjectIdentifier(first)] = 320
            try await wait { webViews(in: controller.view).allSatisfy { abs($0.bounds.width - 320) < 1 } }
            fixture.renderer.finishResize(first, key: narrowKey)
            #expect(first.capturedImage == nil)
            fixture.renderer.setCaptureAllowed(first, true)
            try await wait { first.capturedImage?.key == narrowKey }
            let returnedCapture = try #require(first.capturedImage)
            let returnedPixel = try await Self.centerPixel(returnedCapture.data)
            #expect(returnedPixel.red > 240 && returnedPixel.green < 15 && returnedPixel.blue < 15)
            #expect(returnedCapture.id != narrowCapture.id && returnedCapture.id != wideCapture.id)
            #expect(first.page === firstPage)
            #expect(try await firstPage.callJavaScript("return window.resizeToken;", contentWorld: .page) as? String == "retained")
            #expect(try await firstPage.callJavaScript("return window.resizeLoads;", contentWorld: .page) as? Int == 1)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func inlineResizeDuringMotionKeepsNativeContentUntilMatchingCaptureIsPrepared() async throws {
        try await withFixture { fixture in
            let motion = InlineMotionFixture()
            motion.visibility.setVisibleRowIDs(["first"])
            try await withInlineVisual(fixture, visibility: motion.visibility, content: { _ in
                InlineMotionView(fixture: motion, url: fixture.reference.url)
            }) { _, view in
                let narrowKey = HTMLVisualLayoutKey(digest: fixture.reference.digest, width: 320, theme: theme)
                let wideKey = HTMLVisualLayoutKey(digest: fixture.reference.digest, width: 640, theme: theme)
                try await wait {
                    guard let page = webViews(in: view).first else { return false }
                    return effectiveOpacity(of: page) > 0.99 && fixture.renderer.snapshot(for: narrowKey).image != nil
                }
                let original = try #require(webViews(in: view).first)
                _ = try await original.evaluateJavaScript("window.resizeToken='retained';")
                motion.visibility.setScrollPhase(.decelerating)
                try await wait { motion.observedMoving == true && effectiveOpacity(of: original) == 0 }

                motion.width = 640
                try await wait { abs(original.bounds.width - 640) < 1 }
                #expect(effectiveOpacity(of: original) > 0.99)
                #expect(original.window != nil)
                #expect(webViews(in: view).first === original)
                try await wait {
                    !motion.first.isResizing && motion.first.key == wideKey
                        && motion.first.needsSnapshot && motion.first.capture == nil
                }
                #expect(effectiveOpacity(of: original) > 0.99)
                #expect(fixture.renderer.snapshot(for: wideKey).image == nil)
                #expect(try await original.evaluateJavaScript("window.resizeToken") as? String == "retained")

                motion.visibility.setScrollPhase(.idle)
                try await wait { motion.observedMoving == false && fixture.renderer.snapshot(for: wideKey).image != nil }
                motion.visibility.setScrollPhase(.decelerating)
                try await wait { motion.observedMoving == true && effectiveOpacity(of: original) == 0 }
                #expect(abs(original.bounds.width - 640) < 1)
                #expect(webViews(in: view).first === original)
                motion.width = 320
                try await wait { abs(original.bounds.width - 320) < 1 }
                #expect(effectiveOpacity(of: original) > 0.99)
                #expect(try await original.evaluateJavaScript("window.resizeToken") as? String == "retained")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func expansionRunsItsOwnScrollingPageWithoutChangingInlineHeight() async throws {
        try await withFixture { fixture in
            let inline = fixture.start()
            try await wait { inline.status == .live && inline.measured }
            let inlineHeight = inline.height
            let key = try #require(inline.key)
            #expect(fixture.renderer.height(for: key) == inlineHeight)
            let expansion = HTMLVisualInstance(surface: .viewer)
            fixture.start(expansion)
            try await wait { expansion.status == .live && expansion.measured }
            #expect(expansion.activity?.kind == .selected)
            let inlinePage = try #require(inline.page)
            let expandedPage = try #require(expansion.page)
            #expect(inlinePage !== expandedPage)
            _ = try await expandedPage.callJavaScript("document.getElementById('content').style.height='240px';",
                contentWorld: .page)
            try await wait { expansion.height >= 240 }
            #expect(fixture.renderer.height(for: key) == inlineHeight)
            #expect(inline.height == inlineHeight)
            let overflow = "return document.documentElement.style.getPropertyValue('overflow');"
            #expect(try await expandedPage.callJavaScript(overflow, contentWorld: .page) as? String == "clip auto")
            #expect(try await inlinePage.callJavaScript(overflow, contentWorld: .page) as? String == "clip")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func selectedWaitingRequestWinsReleasedSlotWhenEveryAdmissionIsPinned() async throws {
        try await withFixture { fixture in
            let admitted = (0..<3).map { _ in HTMLVisualInstance(surface: .viewer) }
            for instance in admitted { fixture.startHoldingDocument(instance) }
            try await wait { admitted.allSatisfy { $0.status == .loading } }
            let automatic = fixture.start()
            try await wait { automatic.waiting }
            let selected = HTMLVisualInstance(surface: .inline)
            fixture.start(selected)
            try await wait { selected.waiting }
            fixture.renderer.promote(selected)
            #expect(admitted.allSatisfy { $0.status == .loading && $0.pinned })
            #expect(selected.waiting)
            await fixture.stop(admitted[2])
            try await wait { selected.status == .live }
            #expect(automatic.waiting)
            #expect(admitted[0].status == .loading && admitted[1].status == .loading)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func selectionBeforeRequestReplacesAnUnpinnedPageWithoutSecondPromotion() async throws {
        try await withFixture { fixture in
            let expanded = HTMLVisualInstance(surface: .viewer)
            fixture.start(expanded)
            try await wait { expanded.status == .live }
            await fixture.stop(expanded)
            #expect(expanded.pinned && expanded.page == nil)
            fixture.start(expanded)
            try await wait { expanded.status == .live }
            let expandedPage = try #require(expanded.page)
            let live = [fixture.start(), fixture.start()]
            try await wait { live.allSatisfy { $0.status == .live } }
            let displaced = try #require(live[0].activity)
            let selected = HTMLVisualInstance(surface: .inline)
            fixture.renderer.promote(selected)
            fixture.start(selected)
            try await wait { selected.status == .live }
            #expect(live[0].status == .suspended)
            #expect(displaced.releaseReason == .selectedEviction)
            #expect(live[1].status == .live)
            #expect(expanded.page === expandedPage && expanded.status == .live)
            #expect(fixture.pins[ObjectIdentifier(expanded)]?.last == true)
            #expect(fixture.instances.filter { $0.page != nil }.count == 3)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func releasedPageBridgeCannotChangeReplacementGeometryOrPin() async throws {
        try await withFixture { fixture in
            let instance = fixture.start()
            try await wait { instance.status == .live && instance.height == 80 }
            let oldPage = try #require(instance.page)
            await fixture.stop(instance)
            fixture.start(instance)
            try await wait { instance.status == .live && instance.height == 80 }
            let replacement = try #require(instance.page)
            #expect(replacement !== oldPage)
            let pinEvents = fixture.pins[ObjectIdentifier(instance)]?.count
            #expect(try await oldPage.callJavaScript("return typeof window.webkit?.messageHandlers?.rcVisual === 'undefined';",
                contentWorld: .defaultClient) as? Bool == true)
            _ = try await oldPage.callJavaScript("""
                document.getElementById('content').style.height='420px';
                const range=document.createRange();range.selectNodeContents(document.getElementById('content'));
                const selected=new Promise(resolve=>document.addEventListener('selectionchange',resolve,{once:true}));
                document.getSelection().removeAllRanges();document.getSelection().addRange(range);
                try { globalThis.rcVisualMeasure(true); } catch {}
                await selected;
                """, contentWorld: .defaultClient)
            #expect(instance.height == 80)
            #expect(!instance.pinned)
            #expect(fixture.pins[ObjectIdentifier(instance)]?.count == pinEvents)
            _ = try await replacement.callJavaScript("""
                document.getElementById('content').style.height='210px';
                globalThis.rcVisualMeasure(true);
                const range=document.createRange();range.selectNodeContents(document.getElementById('content'));
                document.getSelection().addRange(range);
                """, contentWorld: .defaultClient)
            try await wait { instance.height == 210 && instance.interacting }
            #expect(instance.page === replacement)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func snapshotExportWaitsForIdlePermission() async throws {
        try await withFixture { fixture in
            let instance = fixture.start()
            try await wait { instance.status == .live && instance.measured }
            let activity = try #require(instance.activity)
            #expect(activity.kind == .automatic)
            #expect(activity.layoutEvents > 0)
            #expect(activity.capturesStarted == 0)
            #expect(instance.capture == nil && instance.needsSnapshot)
            #expect(instance.snapshot?.image == nil)
            fixture.renderer.setCaptureAllowed(instance, true)
            try await wait { instance.snapshot?.image != nil }
            #expect(activity.capturesStarted >= activity.capturesCompleted)
            #expect(activity.capturesCompleted > 0)
            #expect(activity.captureDuration > .zero)
            fixture.renderer.setCaptureAllowed(instance, false)
            let revision = instance.snapshot?.revision
            let page = try #require(instance.page)
            _ = try await page.callJavaScript("document.getElementById('content').style.height='260px';globalThis.rcVisualMeasure(true);",
                contentWorld: .defaultClient)
            try await wait { instance.height == 260 }
            #expect(instance.capture == nil && instance.needsSnapshot)
            #expect(instance.snapshot?.revision == revision)
            await fixture.stop(instance)
            #expect(instance.activity == nil)
            #expect(activity.releaseReason == .cancelled)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func failedThemeUpdateReleasesThePageAndAdmission() async throws {
        try await withFixture { fixture in
            let instance = fixture.start()
            try await wait { instance.status == .live }
            let page = try #require(instance.page)
            _ = try await page.callJavaScript("document.documentElement.remove();", contentWorld: .page)
            fixture.renderer.update(instance,
                key: HTMLVisualLayoutKey(digest: fixture.reference.digest, width: 321, theme: theme))
            try await wait { instance.failure != nil && instance.page == nil }
            let replacements = (0..<3).map { _ in fixture.start() }
            try await wait { replacements.allSatisfy { $0.status == .live } }
            #expect(fixture.instances.filter { $0.page != nil }.count == 3)
        }
    }

    private static func restyle(_ declarations: String, media: String = "all") -> String {
        """
        {
            const sheet=new CSSStyleSheet();
            sheet.replaceSync('@media \(media){#content{\(declarations.replacing(";", with: " !important;")) !important;color:transparent}}');
            document.adoptedStyleSheets=[...document.adoptedStyleSheets,sheet];
        }
        """
    }

    private static func filledPDF(width: Double, height: Double) throws -> Data {
        let data = NSMutableData()
        var bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        context.beginPDFPage(nil)
        context.setFillColor(red: 0, green: 0.5, blue: 0.5, alpha: 1)
        context.fill(bounds)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    private struct Pixel: Sendable {
        let red: UInt8
        let green: UInt8
        let blue: UInt8
    }

    @concurrent
    nonisolated private static func centerPixel(_ data: Data) async throws -> Pixel {
        let budget = HTMLVisualRasterBudget(capacity: HTMLVisualRasterBudget.maximumPixels,
            imagePixels: HTMLVisualRasterBudget.maximumImagePixels)
        let image = try #require(await budget.rasterize(data, displayScale: 1, minimumScale: 1)).image
        var bytes = [UInt8](repeating: 0, count: 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(data: buffer.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: -CGFloat(image.width / 2), y: -CGFloat(image.height / 2),
                width: CGFloat(image.width), height: CGFloat(image.height)))
        }
        return Pixel(red: bytes[0], green: bytes[1], blue: bytes[2])
    }
}

@MainActor
@Observable
private final class InlineGeometryFixture {
    var height: CGFloat = 0
}

@MainActor
@Observable
private final class InlineMotionFixture {
    let visibility = TranscriptVisibility()
    let first = HTMLVisualInstance(surface: .inline)
    let second = HTMLVisualInstance(surface: .inline)
    var showSecond = false
    var width: CGFloat = 320
    @ObservationIgnored var observedMoving: Bool?
    @ObservationIgnored var observedScrolling: Bool?
}

private struct InlineMotionView: View {
    let fixture: InlineMotionFixture
    let url: URL

    private var firstVisibility: TranscriptRowVisibility {
        TranscriptRowVisibility(rowID: "first", visibility: fixture.visibility)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                HTMLVisualInline(url: url, title: "First", instance: fixture.first)
                    .environment(\.transcriptRowVisibility, firstVisibility)
                if fixture.showSecond {
                    HTMLVisualInline(url: url, title: "Second", instance: fixture.second)
                        .environment(\.transcriptRowVisibility,
                            TranscriptRowVisibility(rowID: "second", visibility: fixture.visibility))
                }
            }
            .frame(width: fixture.width)
        }
        .onChange(of: firstVisibility.isMoving, initial: true) { _, moving in fixture.observedMoving = moving }
        .onChange(of: firstVisibility.isScrolling, initial: true) { _, scrolling in fixture.observedScrolling = scrolling }
    }
}
