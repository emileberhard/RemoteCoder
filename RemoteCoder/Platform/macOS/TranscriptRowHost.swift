#if os(macOS)
import AppKit
import OSLog
import SwiftUI

struct TranscriptHostEnvironment: Equatable {
    let interfaceScale: CGFloat
    let dynamicTypeSize: DynamicTypeSize
    let colorScheme: ColorScheme
    let colorSchemeContrast: ColorSchemeContrast
    let displayScale: CGFloat
    let layoutDirection: LayoutDirection
    let locale: Locale
    let scenePhase: ScenePhase
    let surfaceVisibility: SurfaceVisibility
    let energyPolicy: AppEnergyPolicy
    let reduceMotion: Bool
    let reduceTransparency: Bool
    let differentiateWithoutColor: Bool
    let isEnabled: Bool
    let imageSource: ChatImageSource?
    let htmlVisualSource: HTMLVisualSource?
    let visualScreen: ObjectIdentifier?
    let htmlVisualTheme: HTMLVisualTheme?
    let htmlVisualCaptureAllowed: Bool
    let htmlVisualSnapshotsOnly: Bool
    let siteIcons: ObjectIdentifier?
    let agentConversationOpener: ObjectIdentifier?
    let reviewPresentation: ObjectIdentifier?
    let themeStore: ObjectIdentifier
    let codeExportPresenter: ObjectIdentifier

    @MainActor init(_ environment: EnvironmentValues, themeStore: AppThemeStore, codeExportPresenter: TranscriptCodeExportPresenter) {
        interfaceScale = environment.interfaceScale
        dynamicTypeSize = environment.dynamicTypeSize
        colorScheme = environment.colorScheme
        colorSchemeContrast = environment.colorSchemeContrast
        displayScale = environment.displayScale
        layoutDirection = environment.layoutDirection
        locale = environment.locale
        scenePhase = environment.scenePhase
        surfaceVisibility = environment.surfaceVisibility
        energyPolicy = environment.appEnergyPolicy
        reduceMotion = environment.accessibilityReduceMotion
        reduceTransparency = environment.accessibilityReduceTransparency
        differentiateWithoutColor = environment.accessibilityDifferentiateWithoutColor
        isEnabled = environment.isEnabled
        imageSource = environment.chatImageSource
        htmlVisualSource = environment.htmlVisualSource
        visualScreen = environment.visualScreen.map(ObjectIdentifier.init)
        htmlVisualTheme = environment.htmlVisualTheme
        htmlVisualCaptureAllowed = environment.htmlVisualCaptureAllowed
        htmlVisualSnapshotsOnly = environment.htmlVisualSnapshotsOnly
        siteIcons = environment.siteIcons.map(ObjectIdentifier.init)
        reviewPresentation = environment.reviewPresentation.map(ObjectIdentifier.init)
        agentConversationOpener = environment.agentConversationOpener.map(ObjectIdentifier.init)
        self.themeStore = ObjectIdentifier(themeStore)
        self.codeExportPresenter = ObjectIdentifier(codeExportPresenter)
    }

    func readingLayout(columnWidth: CGFloat) -> TranscriptReadingLayout {
        TranscriptReadingLayout(columnWidth: columnWidth, interfaceScale: interfaceScale,
            dynamicTypeSize: String(describing: dynamicTypeSize), localeIdentifier: locale.identifier,
            isRightToLeft: layoutDirection == .rightToLeft)
    }

    func reflows(comparedTo previous: Self) -> Bool {
        interfaceScale != previous.interfaceScale || dynamicTypeSize != previous.dynamicTypeSize
            || layoutDirection != previous.layoutDirection || locale != previous.locale
    }
}

@MainActor
final class TranscriptLogicalRow {
    var inputs: TranscriptRowInputs
    let presentation: TranscriptRowPresentation
    var height: CGFloat

    init(inputs: TranscriptRowInputs, presentations: TranscriptRowPresentations, width: CGFloat, scale: CGFloat, htmlVisualTheme: HTMLVisualTheme?, htmlVisualSource: HTMLVisualSource?) {
        self.inputs = inputs
        presentation = TranscriptRowPresentation(store: presentations, rowID: inputs.row.id)
        if inputs.row.message?.inputDocument != nil {
            height = 40 * scale
        } else if let message = inputs.row.message {
            let charactersPerLine = max(24, width / (7 * scale))
            height = min(1_600 * scale, max(32 * scale,
                ceil(CGFloat(message.text.utf8.count) / charactersPerLine) * 18 * scale + 16 * scale))
            let side = ComposerMetrics.attachmentTileHeight * scale
            let columns = max(1, Int((width - 48 - 28 + 5) / (side + 5)))
            var photos = 0
            for attachment in message.attachments {
                if message.inlineContent != nil, case .text = attachment.content { continue }
                if attachment.isPhoto {
                    if photos % columns == 0 { height += side + (photos == 0 ? 12 : 5) }
                    photos += 1
                } else {
                    photos = 0
                    height += side + 12
                }
            }
        } else {
            switch inputs.row.kind {
            case .activity, .content(.activity): height = 56 * scale
            case .content(.agentInput): height = 40 * scale
            case .content(.question): height = 260 * scale
            case .content(.viewedImages(_, let images)):
                height = PhotoStripMetrics(count: images.count, width: width, scale: scale).height
            case .content(.visual(let visual)):
                height = Self.visualHeight(visual, width: width, scale: scale, theme: htmlVisualTheme, source: htmlVisualSource)
            default: height = 24 * scale
            }
        }
        height += inputs.row.verticalPadding + inputs.actionHeight(scale: scale)
    }

    func update(_ next: TranscriptRowInputs, width: CGFloat, environment: TranscriptHostEnvironment) {
        if case .content(.viewedImages(_, let old)) = inputs.row.kind,
           case .content(.viewedImages(_, let images)) = next.row.kind, old.count != images.count {
            height = PhotoStripMetrics(count: images.count, width: width, scale: environment.interfaceScale).height
                + next.row.verticalPadding
        }
        if case .content(.visual(let old)) = inputs.row.kind, case .content(.visual(let new)) = next.row.kind,
           old.placement != new.placement || old.version.reference.digest != new.version.reference.digest {
            height = Self.visualHeight(new, width: width, scale: environment.interfaceScale,
                                       theme: environment.htmlVisualTheme, source: environment.htmlVisualSource)
                + next.row.verticalPadding + next.actionHeight(scale: environment.interfaceScale)
        } else {
            height += next.actionHeight(scale: environment.interfaceScale) - inputs.actionHeight(scale: environment.interfaceScale)
        }
        inputs = next
    }

    private static func visualHeight(_ visual: VisualRow, width: CGFloat, scale: CGFloat,
                                     theme: HTMLVisualTheme?, source: HTMLVisualSource?) -> CGFloat {
        if visual.placement == .earlier { return 30 * scale }
        guard let theme else { return 180 }
        let key = HTMLVisualLayoutKey(digest: visual.version.reference.digest, width: max(1, Int(width.rounded())), theme: theme)
        let height = source?.renderer.height(for: key) ?? 180
        if let available = source?.preparation.transcriptFit.available,
           !HTMLVisualInlineHeight.fits(height, transcriptHeight: available) { return 44 * scale }
        return min(HTMLVisualInlineHeight.limit(interfaceScale: scale), CGFloat(height)) + 28 * scale
    }
}

@MainActor
final class TranscriptRowHost {
    private static let logger = AppLogger(category: "Transcript")
    let view: NSHostingView<AnyView>
    weak var surfaceActivity: TranscriptSurfaceActivity?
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

    init(inputs: TranscriptRowInputs) {
        self.inputs = inputs
        let hostingView = TranscriptHostingView(rootView: AnyView(EmptyView()))
        view = hostingView
        hostingView.onDetachedLayout = { [weak self] in
            if self?.surfaceActivity?.state == .detached { PerfBuild.count("native.detachedLayout") }
        }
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

private final class TranscriptHostingView: NSHostingView<AnyView> {
    var onDetachedLayout: () -> Void = {}

    override func layout() {
        let span = PerfBuild.span("native.rowLayout"); defer { span.end() }
        PerfBuild.count("native.rowLayouts")
        onDetachedLayout()
        super.layout()
    }
}

private extension TranscriptRowInputs {
    func actionHeight(scale: CGFloat) -> CGFloat {
        row.actionTarget?.showsActions(editable: isEditable) == true ? ControlMetrics.minimumTarget * scale : 0
    }
}
#endif
