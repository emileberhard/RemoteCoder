import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct VisualViewer: View {
    let screen: ChatScreenModel
    var dragToClose: AnyGesture<DragGesture.Value>? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rendering: VisualVersion?
    @State private var lastPage: WebPage?
    @State private var still: CGImage?
    @State private var viewport = CGSize.zero

    var body: some View {
        Group { viewerContent }.htmlVisualEnvironment()
    }

    @ViewBuilder private var viewerContent: some View {
        if let selection = screen.viewer.resolve(in: screen.visuals) {
            VStack(spacing: 0) {
                HStack {
                    Button("Close", systemImage: "chevron.down") { screen.viewer.close() }
                        .labelStyle(.iconOnly)
                    Spacer()
                    if selection.visual.versions.count > 1 || !screen.visuals.coversNewestHistory {
                        AppMenu {
                            Button(screen.visuals.coversNewestHistory ? "Latest" : "Newest loaded") {
                                screen.viewer.show(version: nil)
                            }
                            ForEach(Array(selection.visual.earlier.enumerated()), id: \.element) { index, version in
                                Button("Version \(index + 1)") { screen.viewer.show(version: version) }
                            }
                        } label: {
                            Label(selection.visual.title, systemImage: "chevron.down")
                                .lineLimit(1)
                        }
                    } else { Text(selection.visual.title).scaledFont(.headline).lineLimit(1) }
                    Spacer()
                    let pointing = screen.viewer.presented?.pointing == true
                    Button("Point", systemImage: pointing ? "scope" : "viewfinder") {
                        screen.viewer.setPointing(!pointing)
                        HapticService.shared.play(pointing ? .toggleOff : .toggleOn)
                    }
                    .labelStyle(.iconOnly)
                    .tint(pointing ? .accentColor : .secondary)
                    .accessibilityAddTraits(pointing ? .isSelected : [])
                    share(selection.version, title: selection.visual.title)
                }
                .padding(12)
                .buttonStyle(.borderless)
                .gesture(dragToClose, including: dragToClose == nil ? .none : .all)
                ZStack {
                    if let rendering {
                        VisualViewerPage(screen: screen, visual: screen.viewer.presented?.visual, version: rendering) { page in
                            lastPage = page
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { still = nil }
                        }
                        .id(rendering)
                    }
                    if let still {
                        Image(decorative: still, scale: 1).resizable().scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .transition(.opacity)
                    }
                }
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { viewport = $0 }
                .task(id: selection.version) {
                    guard rendering != selection.version else { return }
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
                    rendering = selection.version
                }
            }
        }
    }

    @concurrent
    private static func decodeStill(_ data: Data) async -> CGImage? {
        guard data.count <= 4 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    @ViewBuilder private func share(_ version: VisualVersion, title: String) -> some View {
        VisualShare(documents: screen.htmlVisualDocuments, version: version, title: title)

    }
}

private struct VisualViewerPage: View {
    let screen: ChatScreenModel
    let visual: VisualID?
    let version: VisualVersion
    let ready: (WebPage?) -> Void
    @Environment(\.htmlVisualTheme) private var theme
    @Environment(\.openURL) private var openURL
    @State private var instance = HTMLVisualInstance(surface: .viewer)
    @State private var surface = UUID()
    @State private var anchor = HTMLVisualFrameAnchor()
    @State private var width = 360
    @State private var issues = VisualPageIssues()
    @State private var dialogs = HostHTMLDialogs()

    private var pins: [ComposerAttachment] {
        guard let visual else { return [] }
        return screen.composerAttachments.filter {
            $0.visualPin?.title.utf8.elementsEqual(visual.title.utf8) == true && $0.visualPin?.version == version.reference.digest
        }
    }

    var body: some View {
        Group {
            if let page = instance.page {
                WebView(page).webViewContentBackground(.hidden).htmlVisualFrameAnchor(anchor)
                    .opacity(instance.status == .live ? 1 : 0)
            } else if case .unavailable = instance.status {
                ContentUnavailableView("Visual no longer available", systemImage: "rectangle.slash")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Int.self, of: { max(1, Int($0.size.width.rounded())) }) { width = $0 }
        .onChange(of: instance.status) { _, status in
            switch status {
            case .live: ready(instance.page)
            case .unavailable: ready(nil)
            default: break
            }
        }
        .onChange(of: layoutKey) { _, key in
            if let key { screen.htmlVisualRenderer.update(instance, key: key) }
        }
        .task(id: theme != nil) {
            guard let layoutKey, let visual else { return }
            let row = VisualRow(title: visual.title, turnID: nil, version: version, placement: .latest)
            let issues = issues
            let channel = screen.pageChannel(for: visual, version: version, surface: surface) { event in
                guard screen.viewer.resolve(in: screen.visuals)?.version == version else { return }
                switch event {
                case .pin(let label, let selector):
                    guard screen.viewer.presented?.pointing == true else { return }
                    screen.addVisualPin(to: visual, version: version, label: label, selector: selector)
                case .unpin(let number):
                    let pins = screen.composerAttachments.filter {
                        $0.visualPin?.title.utf8.elementsEqual(visual.title.utf8) == true
                            && $0.visualPin?.version == version.reference.digest
                    }
                    if number > 0, number <= pins.count { screen.removeAttachment(pins[number - 1]) }
                case .error(let message): issues.record(message, row: row)
                }
            }
            let documents = screen.htmlVisualDocuments
            await screen.htmlVisualRenderer.run(instance, reference: version.reference, key: layoutKey,
                document: { try await documents.document(version.reference) }, channel: channel, dialogs: dialogs,
                open: { [files = ChatImageSource(screen: screen), openURL, anchor, surface] in
                    HTMLVisualInline.open($0, files: files, openURL: openURL, anchor: anchor, scope: surface)
                }, onPinChange: { _ in })
        }
        .task(id: instance.page.map(ObjectIdentifier.init)) {
            guard let visual, let page = instance.page else { return }
            for await state in await screen.target.visualStates.updates(for: visual, to: surface) {
                guard !Task.isCancelled else { return }
                await HTMLVisualWebContent.deliverState(json: state.json, to: page)
            }
        }
        .task(id: Pointing(on: screen.viewer.presented?.pointing == true, pins: pins, ready: instance.status == .live)) {
            guard instance.status == .live, let page = instance.page else { return }
            await HTMLVisualWebContent.setPointing(screen.viewer.presented?.pointing == true, pins: pins.compactMap {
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


private struct VisualShare: View {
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
