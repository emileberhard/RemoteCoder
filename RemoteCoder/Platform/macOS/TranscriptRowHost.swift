#if os(macOS)
import AppKit
import OSLog
import SwiftUI

@MainActor
final class TranscriptRowHost {
    private static let logger = AppLogger(category: "Transcript")
    let view: TranscriptHostingView
    private(set) var inputs: TranscriptRowInputs
    private(set) var measurement: CGSize?
    private(set) var rootRevision = 0
    #if RC_PERF_HARNESS
    struct AdmissionForBench {
        let row: CGRect
        let viewport: CGRect
        let required: Bool
    }

    struct WorkForBench {
        weak var view: NSView?
        var rootRevision: Int
        var measureRequests: Int
        var measurement: CGSize?
        var acceptedMeasurementChanges: Int
        var rowFrame: CGRect?
        let admission: AdmissionForBench?
    }

    var admissionForBench: AdmissionForBench?
    private var measureRequestsForBench = 0
    private var acceptedMeasurementChangesForBench = 0

    func workForBench(rowFrame: CGRect?) -> WorkForBench {
        WorkForBench(view: view, rootRevision: rootRevision, measureRequests: measureRequestsForBench,
            measurement: measurement, acceptedMeasurementChanges: acceptedMeasurementChangesForBench,
            rowFrame: rowFrame, admission: admissionForBench)
    }
    #endif
    var onMeasurement: () -> Void = {}

    init(inputs: TranscriptRowInputs, activity: TranscriptSurfaceActivity) {
        self.inputs = inputs
        view = TranscriptHostingView(rootView: AnyView(EmptyView()))
        view.activity = activity
        view.translatesAutoresizingMaskIntoConstraints = false
        view.sizingOptions = []
        view.safeAreaRegions = []
        view.autoresizingMask = []
        view.alphaValue = 0
        PerfBuild.count("native.rowHostCreated")
    }

    func update<Content: View>(inputs: TranscriptRowInputs, content: Content,
                               environment: EnvironmentValues) {
        let span = PerfBuild.span("native.rowHostUpdate"); defer { span.end() }
        PerfBuild.count("native.rowHostUpdated")
        self.inputs = inputs
        rootRevision += 1
        let revision = rootRevision
        measurement = nil
        view.rootView = AnyView(
            content
                .environment(\.self, environment)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: TranscriptHostedRowMeasurement.self, of: {
                    TranscriptHostedRowMeasurement(revision: revision, size: $0.size)
                }) { [weak self] measurement in
                    self?.receive(measurement)
                }
        )
        view.needsLayout = true
    }

    func propose(width: CGFloat) {
        guard view.frame.width != width else { return }
        measurement = nil
        let span = PerfBuild.span("native.rowHostResize"); defer { span.end() }
        let resizeSpan = PerfBuild.span("native.hostResize"); defer { resizeSpan.end() }
        PerfBuild.count("native.rowWidthChanged")
        view.setFrameSize(CGSize(width: width, height: max(view.frame.height, 1)))
    }

    static func acceptsWidth(_ width: CGFloat, proposed: CGFloat) -> Bool {
        abs(width - proposed) < 0.5
    }

    func hasMeasurement(for width: CGFloat) -> Bool {
        measurement.map { Self.acceptsWidth($0.width, proposed: width) } == true
    }

    func layoutIfNeeded() {
        let span = PerfBuild.span("native.rowMeasure"); defer { span.end() }
        PerfBuild.count("native.rowMeasureRequested")
        #if RC_PERF_HARNESS
        measureRequestsForBench += 1
        #endif
        view.layoutSubtreeIfNeeded()
    }

    private func receive(_ value: TranscriptHostedRowMeasurement) {
        guard value.revision == rootRevision else {
            PerfBuild.count("native.rowMeasurementStale")
            return
        }
        let size = value.size
        guard size.width.isFinite, size.width >= 0, size.height.isFinite, size.height >= 0 else {
            PerfBuild.count("native.rowMeasurementRejected")
            Self.logger.error("Rejected nonfinite or negative transcript row measurement")
            return
        }
        guard size.width > 0 else { return }
        guard Self.acceptsWidth(size.width, proposed: view.frame.width) else {
            PerfBuild.count("native.rowMeasurementStale")
            return
        }
        guard measurement != size else { return }
        PerfBuild.count("native.rowMeasured")
        #if RC_PERF_HARNESS
        acceptedMeasurementChangesForBench += 1
        #endif
        measurement = size
        onMeasurement()
    }

    func place(in frame: CGRect) {
        guard view.frame != frame || view.alphaValue == 0 else { return }
        let span = PerfBuild.span("native.rowPlacement"); defer { span.end() }
        if view.frame.size != frame.size {
            let resizeSpan = PerfBuild.span("native.rowHostResize")
            let hostResizeSpan = PerfBuild.span("native.hostResize")
            PerfBuild.count("native.rowSizeChanged")
            view.setFrameSize(frame.size)
            hostResizeSpan.end()
            resizeSpan.end()
        }
        if view.frame.origin != frame.origin {
            PerfBuild.count("native.rowOriginChanged")
            view.setFrameOrigin(frame.origin)
        }
        if view.alphaValue == 0 { view.alphaValue = 1 }
    }

    func remove() {
        rootRevision += 1
        onMeasurement = {}
        view.removeFromSuperview()
        PerfBuild.count("native.rowHostRemoved")
    }
}

private struct TranscriptHostedRowMeasurement: Equatable, Sendable {
    let revision: Int
    let size: CGSize
}

final class TranscriptHostingView: NSHostingView<AnyView> {
    fileprivate weak var activity: TranscriptSurfaceActivity?
    private var deferredLayout = false

    override var needsLayout: Bool {
        get { super.needsLayout }
        set {
            if newValue, activity?.state == .detached {
                deferredLayout = true
            } else {
                super.needsLayout = newValue
            }
        }
    }

    func resumeLayout() {
        guard deferredLayout else { return }
        deferredLayout = false
        needsLayout = true
    }

    override func layout() {
        let span = PerfBuild.span("native.rowLayout"); defer { span.end() }
        PerfBuild.count("native.rowLayouts")
        if activity?.state == .detached { PerfBuild.count("native.detachedLayout") }
        super.layout()
    }
}
#endif
