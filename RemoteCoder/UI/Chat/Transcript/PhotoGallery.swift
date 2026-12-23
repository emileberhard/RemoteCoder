import SwiftUI

@Observable @MainActor
final class PhotoGallery: Identifiable {
    enum Surface { case photo, overview }
    let id = UUID()
    let images: [ViewedMedia]
    var index: Int { didSet { if oldValue != index { zoomed = false } } }
    var zoomed = false
    #if os(macOS)
    var returnsToOverview = false
    #endif
    var surface: Surface
    var page: Int { index / PhotoCollage.pageSize }

    init(images: [ViewedMedia], index: Int, surface: Surface) {
        self.images = images
        self.index = index
        self.surface = surface
    }
}

struct GalleryPresentation: View {
    @Binding var gallery: PhotoGallery?
    @Environment(\.chatImageSource) private var source

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .sheet(item: $gallery) { session in
                #if os(iOS)
                NavigationStack { surface(session) }
                    .animation(.smooth(duration: 0.2), value: session.surface)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .chatPresentationDiagnostics("sheet-photo")
                #else
                surface(session)
                    .frame(minWidth: 360, idealWidth: 780, maxWidth: .infinity,
                           minHeight: 320, idealHeight: 680, maxHeight: .infinity)
                    .presentationSizing(.fitted)
                #endif
            }
    }

    @ViewBuilder private func surface(_ session: PhotoGallery) -> some View {
        if session.surface == .overview {
            GalleryOverview(gallery: session)
        } else if let source {
            GalleryViewer(gallery: session, source: source) { showGrid in
                #if os(macOS)
                let showGrid = showGrid || session.returnsToOverview
                #endif
                if showGrid { session.surface = .overview } else { gallery = nil }
            }
        }
    }
}

private struct GalleryOverview: View {
    let gallery: PhotoGallery
    @Environment(\.chatImageSource) private var source
    @Environment(\.dismiss) private var dismiss
    @State private var scope = UUID()

    var body: some View {
        VStack(spacing: 8) {
            #if os(macOS)
            HStack {
                Spacer()
                Button("Close", systemImage: "xmark", role: .close) { dismiss() }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut(.cancelAction)
            }
            #endif
            if let source {
                GalleryPage(gallery: gallery, page: gallery.page, source: source, scope: scope) { index in
                    gallery.index = index
                    #if os(macOS)
                    gallery.returnsToOverview = true
                    #endif
                    gallery.surface = .photo
                }
                .id(gallery.page)
            }
            if gallery.images.count > PhotoCollage.pageSize {
                GalleryPaging(index: gallery.page, count: (gallery.images.count - 1) / PhotoCollage.pageSize + 1) { page in
                    gallery.index = page * PhotoCollage.pageSize
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        #if os(iOS)
        .navigationTitle("\(gallery.images.count) images")
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", systemImage: "xmark") { dismiss() }
            }
        }
        #else
        .padding(.top, 24)
        #endif
        .modifier(HostFileNestedPresentation(opener: source?.fileOpener, scope: scope))
        .accessibilityAction(.escape) { dismiss() }
    }
}

private struct GalleryPage: View {
    let gallery: PhotoGallery
    let page: Int
    let source: ChatImageSource
    let scope: UUID
    let open: (Int) -> Void
    @State private var previews: [Int: HostImagePreview] = [:]
    @State private var ready = false
    @State private var frames: [CGRect] = []

    private struct LayoutRequest: Equatable {
        let size: CGSize
        let ready: Bool
    }

    var body: some View {
        let start = page * PhotoCollage.pageSize
        let end = min(start + PhotoCollage.pageSize, gallery.images.count)
        GeometryReader { geo in
            let request = LayoutRequest(size: geo.size, ready: ready)
            ZStack(alignment: .topLeading) {
                if frames.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                ForEach(Array(frames.enumerated()), id: \.offset) { offset, frame in
                    let index = start + offset
                    let image = gallery.images[index]
                    Button {
                        open(index)
                    } label: {
                        Group {
                            if let preview = previews[index] {
                                Image(decoded: preview.image).resizable().scaledToFit()
                            } else if ready {
                                Image(systemName: "photo.badge.exclamationmark")
                            } else {
                                Rectangle().fill(.quaternary)
                            }
                        }
                        .frame(width: frame.width, height: frame.height)
                        .clipShape(.rect(cornerRadius: 10))
                        .contentShape(.rect)
                    }
                    .appButtonFeedback()
                    .contextMenu {
                        Button("Open original", systemImage: "arrow.up.forward.square") {
                            source.open(image.url, transition: nil, presentationScope: scope)
                        }
                        Button("Copy Path", systemImage: "doc.on.doc") { HapticService.shared.copy(image.path) }
                    }
                    .accessibilityIdentifier("gallery-tile-\(index)")
                    .accessibilityLabel("View \(image.caption)")
                    .offset(x: frame.minX, y: frame.minY)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .task(id: request) {
                let aspects = (start..<end).map { index -> CGFloat in
                    guard request.ready, let size = previews[index]?.pixelSize else { return 1 }
                    return size.width / size.height
                }
                let layout = await PhotoCollage.frames(aspects: aspects, in: request.size, gap: 6)
                if !Task.isCancelled { frames = layout }
            }
        }
        .task {
            let references = (start..<end).map { source.reference(for: gallery.images[$0].url) }
            let results = await source.previews.thumbnails(references, pixels: HostImagePreviews.overviewPixels)
            guard !Task.isCancelled else { return }
            previews = Dictionary(uniqueKeysWithValues: results.map { (start + $0.key, $0.value) })
            ready = true
        }
    }
}

struct GalleryViewer: View {
    @Bindable var gallery: PhotoGallery
    let source: ChatImageSource
    let close: (Bool) -> Void
    @State private var scope = UUID()

    var body: some View {
        viewer
            .modifier(HostFileNestedPresentation(opener: source.fileOpener, scope: scope))
            .accessibilityAction(.escape) { close(false) }
    }

    #if os(iOS)
    private var viewer: some View {
        TabView(selection: $gallery.index) {
            ForEach(gallery.images.indices, id: \.self) { index in
                GalleryPhoto(gallery: gallery, image: gallery.images[index], source: source, selected: gallery.index == index)
                    .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .interactiveDismissDisabled(gallery.zoomed)
        .navigationTitle(gallery.images.count > 1 ? "\(gallery.index + 1) of \(gallery.images.count)" : "Image")
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", systemImage: "xmark") { close(false) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("gallery-close-photo")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if gallery.images.count > 1 { showAll }
                openOriginal
            }
        }
    }
    #else
    private var viewer: some View {
        VStack(spacing: 0) {
            GalleryPhoto(gallery: gallery, image: gallery.images[gallery.index], source: source, selected: true)
                .id(gallery.index)
            HStack(spacing: 0) {
                if gallery.images.count > 1 { showAll }
                openOriginal
                Spacer(minLength: 0)
                if gallery.images.count > 1 {
                    GalleryPaging(index: gallery.index, count: gallery.images.count) { gallery.index = $0 }
                }
                Spacer(minLength: 0)
                Button("Close image", systemImage: "chevron.down") { close(false) }
                    .accessibilityIdentifier("gallery-close-photo")
                    .keyboardShortcut(.cancelAction)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(GalleryButtonStyle())
            .padding(.horizontal, 12)
        }
        .background { Color.black.ignoresSafeArea() }
        .foregroundStyle(.white)
    }
    #endif

    private var showAll: some View {
        Button("All images", systemImage: "square.grid.2x2") { close(true) }
            .accessibilityIdentifier("gallery-show-all")
    }

    private var openOriginal: some View {
        Button("Open original", systemImage: "arrow.up.forward.square") {
            source.open(gallery.images[gallery.index].url, transition: nil, presentationScope: scope)
        }
    }
}

private struct GalleryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
            .opacity(enabled ? (configuration.isPressed ? 0.6 : 1) : 0.25)
    }
}

private struct GalleryPaging: View {
    let index: Int
    let count: Int
    let go: (Int) -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button("Previous", systemImage: "chevron.backward") { go(index - 1) }
                .disabled(index == 0)
                .keyboardShortcut(.leftArrow, modifiers: [])
            Text("\(index + 1) / \(count)")
                .scaledFont(.callout.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityIdentifier("gallery-position")
            Button("Next", systemImage: "chevron.forward") { go(index + 1) }
                .disabled(index == count - 1)
                .keyboardShortcut(.rightArrow, modifiers: [])
        }
        .labelStyle(.iconOnly)
        .buttonStyle(GalleryButtonStyle())
    }
}

private struct GalleryPhoto: View {
    let gallery: PhotoGallery
    let image: ViewedMedia
    let source: ChatImageSource
    let selected: Bool
    @State private var preview: HostImagePreview?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        let reference = source.reference(for: image.url)
        let shown = preview ?? reference.flatMap { source.previews.cached($0) ?? source.previews.cachedThumbnail($0) }
        Group {
            if let error {
                ContentUnavailableView {
                    Label(image.caption, systemImage: "photo.badge.exclamationmark")
                } description: {
                    Text(error)
                } actions: {
                    Button("Retry") { attempt += 1 }
                }
            } else if let preview = shown {
                #if os(iOS)
                ZoomablePhoto(image: preview.image, selected: selected, gallery: gallery)
                #else
                Image(decoded: preview.image).resizable().scaledToFit()
                #endif
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel(image.caption)
        .accessibilityIdentifier("gallery-photo")
        .task(id: attempt) {
            error = nil
            guard let reference else {
                error = image.caption
                return
            }
            do {
                let loaded = try await source.previews.preview(reference)
                try Task.checkCancellation()
                preview = loaded
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
