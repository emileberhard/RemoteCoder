import SwiftUI

struct TranscriptHostEnvironment: Equatable {
    let interfaceScale: CGFloat
    let dynamicTypeSize: DynamicTypeSize
    let legibilityWeight: LegibilityWeight?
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
    let codeExportPresenter: ObjectIdentifier?

    @MainActor init(_ environment: EnvironmentValues, themeStore: AppThemeStore, codeExportPresenter: AnyObject?) {
        interfaceScale = environment.interfaceScale
        dynamicTypeSize = environment.dynamicTypeSize
        legibilityWeight = environment.legibilityWeight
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
        self.codeExportPresenter = codeExportPresenter.map(ObjectIdentifier.init)
    }

    func readingLayout(columnWidth: CGFloat) -> TranscriptReadingLayout {
        TranscriptReadingLayout(columnWidth: columnWidth, interfaceScale: interfaceScale,
            dynamicTypeSize: String(describing: dynamicTypeSize), localeIdentifier: locale.identifier,
            isRightToLeft: layoutDirection == .rightToLeft)
    }

    func reflows(comparedTo previous: Self) -> Bool {
        interfaceScale != previous.interfaceScale || dynamicTypeSize != previous.dynamicTypeSize
            || legibilityWeight != previous.legibilityWeight || layoutDirection != previous.layoutDirection || locale != previous.locale
    }
}

@MainActor
final class TranscriptLogicalRow {
    var inputs: TranscriptRowInputs
    var id: String { inputs.row.id }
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
            case .content(.changeFootprint(let footprint)):
                height = footprint.estimatedHeight(width: width, scale: scale)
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
        if case .content(.changeFootprint(let old)) = inputs.row.kind,
           case .content(.changeFootprint(let footprint)) = next.row.kind, old != footprint {
            height = footprint.estimatedHeight(width: width, scale: environment.interfaceScale) + next.row.verticalPadding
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

extension TranscriptRowInputs {
    func actionHeight(scale: CGFloat) -> CGFloat {
        row.actionTarget?.showsActions(editable: isEditable) == true ? ControlMetrics.minimumTarget * scale : 0
    }
}
