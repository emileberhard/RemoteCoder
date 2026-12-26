import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct VisualViewerContent: View {
    let screen: ChatScreenModel
    let visual: VisualID
    let version: VisualVersion
    let pointing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.htmlVisualTheme) private var theme
    @Environment(\.displayScale) private var displayScale
    @State private var rendering: VisualVersion?
    @State private var shown: VisualVersion?
    @State private var lastPage: WebPage?
    @State private var scrollOffset: CGPoint?
    @State private var still: CGImage?
    @State private var cardStill = CardStill()
    @State private var width: Int?
    @State private var viewport = CGSize.zero
    @State private var safeBottom: CGFloat = 0
    @State private var screenBottom: CGFloat = 0
    @State private var slow = false

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
                .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).maxY }) { safeBottom = $0 }
            Color.clear
                .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).maxY }) { screenBottom = $0 }
                .ignoresSafeArea(.container, edges: .bottom)
            Color.clear
                .ignoresSafeArea(.container, edges: .vertical)
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { viewport = $0 }
            if let rendering, let width {
                VisualViewerPage(screen: screen, visual: visual, version: rendering, width: width, isVisible: still == nil,
                                 pointing: pointing, scrollOffset: scrollOffset,
                                 bottomInset: max(0, screenBottom - safeBottom).rounded()) { page in
                    lastPage = page
                    shown = rendering
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2).delay(0.2)) {
                        still = nil
                        cardStill.raster = nil
                        slow = false
                    }
                }
                .id(rendering)
                .opacity(still == nil ? 1 : 0)
            }
            if let still {
                Image(decorative: still, scale: 1).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .ignoresSafeArea(.container, edges: .vertical)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            } else if let raster = cardStill.raster, let width {
                Image(decoded: raster.image).resizable().interpolation(.high)
                    .frame(width: CGFloat(width), height: raster.raster.displayHeight)
                    .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
                    .clipped()
                    .ignoresSafeArea(.container, edges: .bottom)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            } else if slow {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
            guard size.width > TranscriptColumn.horizontalMargin * 2 else { return }
            let width = Int((size.width - TranscriptColumn.horizontalMargin * 2).rounded())
            if shown == nil, cardStill.raster?.key.width != width, let key = cardKey(width: width) {
                cardStill.raster = screen.htmlVisualRenderer.presentableRaster(for: key, displayScale: displayScale)
            }
            self.width = width
        }
        .task(id: width) {
            guard shown == nil, cardStill.raster == nil, let width, let key = cardKey(width: width),
                  let raster = await screen.htmlVisualRenderer.preparedRaster(for: key, displayScale: displayScale),
                  !Task.isCancelled, shown == nil else { return }
            cardStill.raster = raster
        }
        .task(id: rendering) {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, shown != rendering || rendering == nil else { return }
            withAnimation(reduceMotion ? nil : .default) { slow = true }
        }
        .task(id: version) {
            guard rendering != version else { return }
            if let page = lastPage {
                let offset = await HTMLVisualWebContent.scrollOffset(of: page)
                guard !Task.isCancelled else { return }
                scrollOffset = offset
            }
            if let page = lastPage, !reduceMotion, viewport.width > 0, viewport.height > 0 {
                let region = CGRect(origin: .zero, size: viewport)
                if let data = try? await page.exported(as: .image(region: .rect(region), snapshotWidth: min(viewport.width, 800))) {
                    let image = await Self.decodeStill(data)
                    guard !Task.isCancelled else { return }
                    still = image
                }
            }
            guard !Task.isCancelled else { return }
            lastPage = nil
            rendering = version
        }
        .onDisappear { cardStill.raster = nil }
    }

    private func cardKey(width: Int) -> HTMLVisualLayoutKey? {
        theme.map { HTMLVisualLayoutKey(digest: version.reference.digest, width: width, theme: $0) }
    }

    @Observable
    @MainActor
    final class CardStill {
        var raster: HTMLVisualPreparedRaster?
    }

    @concurrent
    private static func decodeStill(_ data: Data) async -> CGImage? {
        guard data.count <= 4 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

struct VisualViewerPage: View {
    let screen: ChatScreenModel
    let visual: VisualID
    let version: VisualVersion
    let width: Int
    let isVisible: Bool
    let pointing: Bool
    let scrollOffset: CGPoint?
    let bottomInset: CGFloat
    let ready: (WebPage?) -> Void
    @Environment(\.htmlVisualTheme) private var theme
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var instance = HTMLVisualInstance(surface: .viewer)
    @State private var surface = UUID()
    @State private var anchor = HTMLVisualFrameAnchor()
    @State private var issues = VisualPageIssues()
    @State private var dialogs = HostHTMLDialogs()

    private var pins: [ComposerAttachment] {
        screen.composerAttachments.filter {
            $0.visualPin?.title.utf8.elementsEqual(visual.title.utf8) == true && $0.visualPin?.version == version.reference.digest
        }
    }

    var body: some View {
        ZStack {
            if let page = instance.page {
                WebView(page).webViewContentBackground(.hidden).htmlVisualFrameAnchor(anchor)
                    .opacity(instance.status == .live ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: instance.status == .live)
                    .ignoresSafeArea(.container, edges: .bottom)
            } else if case .unavailable = instance.status {
                ContentUnavailableView("Visual no longer available", systemImage: "rectangle.slash")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: instance.status) {
            switch instance.status {
            case .live:
                if let page = instance.page {
                    await HTMLVisualWebContent.setBottomInset(bottomInset, on: page)
                    if let scrollOffset { await HTMLVisualWebContent.scroll(page, to: scrollOffset) }
                }
                ready(instance.page)
            case .unavailable: ready(nil)
            default: break
            }
        }
        .task(id: bottomInset) {
            guard instance.status == .live, let page = instance.page else { return }
            await HTMLVisualWebContent.setBottomInset(bottomInset, on: page)
        }
        .onChange(of: instance.typing) { _, typing in
            screen.viewer.hold(typing ? version : nil, of: visual)
        }
        .onChange(of: layoutKey) { _, key in
            if let key { screen.htmlVisualRenderer.update(instance, key: key) }
        }
        .onChange(of: isVisible && scenePhase == .active && instance.status == .live, initial: true) { _, visible in
            instance.setMicrophoneVisibility(visible)
        }
        .onDisappear { instance.setMicrophoneVisibility(false) }
        .onChange(of: scenePhase == .background) { _, hidden in
            instance.channel?.commands.isPaused = hidden
        }
        .task(id: theme == nil ? nil : instance.microphoneRevision) {
            guard let layoutKey else { return }
            let row = VisualRow(title: visual.title, turnID: nil, version: version, placement: .latest)
            let issues = issues
            let channel = screen.pageChannel(for: visual, version: version, surface: surface) { event in
                guard screen.viewer.resolve(in: screen.visuals)?.version == version else { return }
                switch event {
                case .pin(let label, let selector):
                    guard screen.viewer.presented?.pointing == true else { return }
                    screen.addVisualPin(to: visual, version: version, label: label, selector: selector)
                case .unpin(let number):
                    if number > 0, number <= pins.count { screen.removeAttachment(pins[number - 1]) }
                case .error(let message): issues.record(message, row: row)
                }
            }
            channel.commands.isPaused = scenePhase == .background
            let documents = screen.htmlVisualDocuments
            await screen.htmlVisualRenderer.run(instance, reference: version.reference, key: layoutKey,
                document: { try await documents.document(version.reference) }, channel: channel, dialogs: dialogs,
                open: { [files = ChatImageSource(screen: screen), openURL, anchor, surface] in
                    HTMLVisualInline.open($0, files: files, openURL: openURL, anchor: anchor, scope: surface)
                }, onPinChange: { _ in })
        }
        .task(id: instance.page.map(ObjectIdentifier.init)) {
            guard let page = instance.page else { return }
            for await state in await screen.target.visualStates.updates(for: visual, to: surface) {
                guard !Task.isCancelled else { return }
                await HTMLVisualWebContent.deliverState(json: state.json, to: page)
            }
        }
        .task(id: Pointing(on: pointing, pins: pins, ready: instance.status == .live)) {
            guard instance.status == .live, let page = instance.page else { return }
            await HTMLVisualWebContent.setPointing(pointing, pins: pins.compactMap {
                attachment in
                attachment.visualPin.map { ["id": attachment.id.uuidString, "label": $0.label, "selector": $0.selector] }
            }, on: page)
        }
        .modifier(HostFileNestedPresentation(opener: screen.target.fileOpener, scope: surface))
        .modifier(HostHTMLDialogPresentation(dialogs: dialogs, title: nil))
    }

    private var layoutKey: HTMLVisualLayoutKey? {
        theme.map { HTMLVisualLayoutKey(digest: version.reference.digest, width: width, theme: $0) }
    }

    private struct Pointing: Equatable {
        let on: Bool
        let pins: [ComposerAttachment]
        let ready: Bool
    }
}

struct VisualVersionMenu: View {
    let screen: ChatScreenModel
    let visual: Visual
    let pinnedVersion: VisualVersion?

    var body: some View {
        if !visual.earlier.isEmpty || pinnedVersion != nil {
            AppMenu(trigger: .toolbarItem) {
                Picker("Version", selection: Binding(get: { pinnedVersion },
                                                     set: { screen.viewer.show(version: $0) })) {
                    Text(screen.visuals.coversNewestHistory ? "Latest" : "Newest loaded").tag(VisualVersion?.none)
                    ForEach(Array(visual.earlier.enumerated()), id: \.element) { index, version in
                        Text("Version \(index + 1)").tag(Optional(version))
                    }
                    if let pinned = pinnedVersion, !visual.earlier.contains(pinned) {
                        Text("Earlier version").tag(Optional(pinned))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Version", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
            }
            .accessibilityIdentifier("visual-viewer-versions")
        }
    }
}

struct VisualPointToggle: View {
    let viewer: VisualViewerModel
    let pointing: Bool

    var body: some View {
        Toggle("Point", systemImage: "scope", isOn: Binding(
            get: { pointing },
            set: { pointing in
                viewer.setPointing(pointing)
                HapticService.shared.play(pointing ? .toggleOn : .toggleOff)
            }))
            .accessibilityIdentifier("visual-viewer-point")
    }
}

struct VisualShare: View {
    let documents: HTMLVisualDocumentStore
    let version: VisualVersion
    let title: String
    @Environment(\.htmlVisualTheme) private var theme

    var body: some View {
        if let theme {
            ShareLink(item: HTMLVisualExport(title: title, theme: theme, reference: version.reference,
                documents: documents), preview: SharePreview(title))
                .labelStyle(.iconOnly)
        }
    }
}
