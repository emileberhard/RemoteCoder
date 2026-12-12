import Foundation
import Testing
@testable import RemoteCoderCore

@MainActor
struct TranscriptReadingCaptureTests {
    @Test func retainedRunwayUsesMeasuredViewportHeightAndLeavesUnavailableGeometryUnknown() {
        let capture = TranscriptReadingCapture()
        #expect(capture.runwayViewportCount(from: ["header", "retained"]) == nil)
        capture.setFrame(CGRect(x: 0, y: 0, width: 600, height: 28), rowID: "retained")
        #expect(capture.runwayViewportCount(from: ["header", "retained"]) == nil)
        capture.updateViewport(CGRect(x: 0, y: 2_240, width: 600, height: 1_190))
        #expect((capture.runwayViewportCount(from: ["header", "retained"]) ?? .infinity) < 2)
        capture.updateViewport(CGRect(x: 0, y: 2_240, width: 600, height: 700))
        #expect((capture.runwayViewportCount(from: ["header", "retained"]) ?? 0) > 2.5)
        capture.setFrame(CGRect(x: 0, y: 2_000, width: 600, height: 28), rowID: "later")
        #expect((capture.runwayViewportCount(from: ["header", "later", "retained"]) ?? .infinity) < 1)
        capture.retainRows([])
        #expect(capture.runwayViewportCount(from: ["header", "retained"]) == nil)
    }

    @Test func readingTargetsUseTheVisibleViewportRatherThanTheWholeScreen() throws {
        let viewport = CGRect(x: 0, y: 62, width: 370, height: 678)
        let top = try #require(TranscriptReadingAnchor(rowID: "command", frame: CGRect(x: 16, y: 62, width: 338, height: 50), viewport: viewport))
        #expect(top.identityAlignment == 0)
        let middle = try #require(TranscriptReadingAnchor(rowID: "command", frame: CGRect(x: 16, y: 376, width: 338, height: 50), viewport: viewport))
        #expect(middle.identityAlignment == 0.5)
        #expect(TranscriptReadingAnchor(rowID: "gone", frame: CGRect(x: 16, y: -100, width: 338, height: 50), viewport: viewport) == nil)
        #expect(TranscriptReadingAnchor(rowID: "unmeasured", frame: .zero, viewport: viewport) == nil)
    }

    @Test func aRowStraddlingTheViewportEdgeIsAReadingTargetAtItsCurrentOffset() throws {
        let viewport = CGRect(x: 0, y: 62, width: 370, height: 678)
        for frame in [CGRect(x: 16, y: -238, width: 338, height: 500),
            CGRect(x: 16, y: 500, width: 338, height: 400), CGRect(x: 16, y: -300, width: 338, height: 900),
            CGRect(x: 16, y: 374, width: 338, height: 900)] {
            let reading = try #require(TranscriptReadingAnchor(rowID: "reply", frame: frame, viewport: viewport))
            let alignment = try #require(reading.identityAlignment)
            #expect(abs(frame.minY + alignment * frame.height - viewport.minY - alignment * viewport.height) < 1e-9)
        }
        let nearlyViewportTall = try #require(TranscriptReadingAnchor(rowID: "reply",
            frame: CGRect(x: 16, y: -300, width: 338, height: 700), viewport: viewport))
        #expect(nearlyViewportTall.identityAlignment == nil)
    }

    @Test func theReadingTargetIsTheRowWithTheSmallestRepresentableAnchor() throws {
        let capture = TranscriptReadingCapture()
        capture.updateViewport(CGRect(x: 0, y: 0, width: 370, height: 600))
        for (id, frame) in ["above": CGRect(x: 16, y: -200, width: 338, height: 450),
            "whole": CGRect(x: 16, y: 100, width: 338, height: 200), "below": CGRect(x: 16, y: 500, width: 338, height: 300)] {
            capture.setFrame(frame, rowID: id)
        }
        #expect(capture.readingTarget()?.rowID == "whole")
        capture.retainRows([])
        for (id, frame) in ["upper": CGRect(x: 16, y: -600, width: 338, height: 1_000),
            "lower": CGRect(x: 16, y: 412, width: 338, height: 1_000), "gone": CGRect(x: 16, y: -1_700, width: 338, height: 1_000)] {
            capture.setFrame(frame, rowID: id)
        }
        #expect(capture.readingTarget()?.rowID == "lower")
        capture.retainRows([])
        capture.setFrame(CGRect(x: 16, y: 700, width: 338, height: 50), rowID: "gone")
        #expect(capture.readingTarget() == nil)
    }

    @Test func viewportTicksOnlyUpdateTheNextExplicitCapture() throws {
        let position = TranscriptReadingPosition()
        let capture = TranscriptReadingCapture()
        let scope = UUID()
        var modeReads = 0
        capture.attach(position, scope: scope) {
            modeReads += 1
            return .reading
        }
        for index in 0..<600 {
            capture.setFrame(CGRect(x: 0, y: index * 20, width: 600, height: 20), rowID: "reading-\(index)")
        }
        capture.updateViewport(CGRect(x: 0, y: 5, width: 600, height: 100))
        position.capture(scope: scope)
        let initial = try #require(position.anchor)
        #expect(initial.rowID == "reading-0")
        #expect(modeReads == 1)
        for index in 60..<80 {
            capture.updateViewport(CGRect(x: 0, y: index * 20 + 5, width: 600, height: 100))
        }
        #expect(modeReads == 1)
        #expect(position.anchor == initial)
        position.capture(scope: scope)
        #expect(modeReads == 2)
        #expect(position.anchor?.rowID == "reading-79")
        #expect(position.anchor?.rowOffset == 5)
        #expect(!position.isFollowingLatest)
    }

    @Test func removingMountedRowsPrunesTheirFramesAndDetachFlushesTheRemainingPoint() throws {
        let position = TranscriptReadingPosition()
        let capture = TranscriptReadingCapture()
        let scope = UUID()
        capture.attach(position, scope: scope) { .reading }
        capture.setFrame(CGRect(x: 0, y: 0, width: 600, height: 20), rowID: "removed")
        capture.setFrame(CGRect(x: 0, y: 20, width: 600, height: 20), rowID: "retained")
        capture.updateViewport(CGRect(x: 0, y: 0, width: 600, height: 100))
        capture.retainRows(["retained"])
        capture.detach()
        #expect(position.anchor?.rowID == "retained")
        let saved = try #require(position.anchor)
        capture.updateViewport(CGRect(x: 0, y: 25, width: 600, height: 100))
        position.capture(scope: scope)
        #expect(position.anchor == saved)
    }
}
