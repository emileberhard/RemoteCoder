import SwiftUI

struct PhotoStripMetrics: Equatable {
    let columns: Int
    let visible: Int
    let overflow: Int
    let edge: CGFloat
    let gap: CGFloat
    let inset: CGFloat
    let action: CGFloat
    let height: CGFloat
    let width: CGFloat

    init(count: Int, width: CGFloat, scale: CGFloat) {
        let inset = 6 * scale
        let gap = 5 * scale
        let action = max(44, 49 * scale)
        let available = max(1, width - inset - gap - action)
        let columns = max(1, min(5, count, Int((available + gap) / (max(44, 50 * scale) + gap))))
        let edge = min(56 * scale, (available + gap) / CGFloat(columns) - gap)
        let capacity = columns * 2
        let visible = count > capacity ? capacity - 1 : count
        self.columns = columns
        self.visible = visible
        overflow = count - visible
        self.edge = max(1, edge)
        self.gap = gap
        self.inset = inset
        self.action = action
        self.height = 2 * inset + (count > columns ? 2 * self.edge + gap : self.edge)
        self.width = inset + CGFloat(columns) * (self.edge + gap) + action
    }
}

struct ViewedImageStrip: View {
    let images: [ViewedMedia]
    @Environment(\.interfaceScale) private var scale
    @Environment(\.chatImageSource) private var source
    @Environment(\.surfaceVisibility) private var surface
    @Environment(\.transcriptRowVisibility) private var visibility
    @Environment(\.scenePhase) private var scenePhase
    @State private var width: CGFloat = 360
    @State private var anchors = GalleryAnchors()

    var body: some View {
        let metrics = PhotoStripMetrics(count: images.count, width: width, scale: scale)
        let active = visibility?.isVisible == true && surface.isVisible && scenePhase == .active
        HStack(spacing: metrics.gap) {
            ZStack(alignment: .topLeading) {
                ForEach(Array(images.prefix(metrics.visible).enumerated()), id: \.element.rowID) { index, image in
                    Button { present(.photo, at: index) } label: {
                        GalleryThumbnail(image: image, active: active)
                            .frame(width: metrics.edge, height: metrics.edge)
                            .clipShape(.rect(cornerRadius: 12 * scale))
                            .contentShape(.rect)
                    }
                    .appButtonFeedback()
                    .galleryAnchor(image.rowID, in: anchors)
                    .accessibilityLabel("Viewed \(image.caption)")
                    .accessibilityIdentifier("viewed-photo-\(index)")
                    .offset(x: CGFloat(index % metrics.columns) * (metrics.edge + metrics.gap),
                            y: CGFloat(index / metrics.columns) * (metrics.edge + metrics.gap))
                }
                if metrics.overflow > 0 {
                    Button { present(.overview, at: metrics.visible) } label: {
                        Text("+\(metrics.overflow)")
                            .scaledFont(.callout.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .frame(width: metrics.edge, height: metrics.edge)
                            .background(.quaternary, in: .rect(cornerRadius: 12 * scale))
                            .contentShape(.rect)
                    }
                    .appButtonFeedback()
                    .galleryAnchor(GalleryAnchors.overflow, in: anchors)
                    .accessibilityLabel("Show \(metrics.overflow) more images")
                    .offset(x: CGFloat(metrics.columns - 1) * (metrics.edge + metrics.gap), y: metrics.edge + metrics.gap)
                }
            }
            .frame(width: metrics.width - metrics.inset - metrics.action - metrics.gap,
                   height: metrics.height - 2 * metrics.inset, alignment: .topLeading)
            Button { present(images.count == 1 ? .photo : .overview, at: 0) } label: {
                HStack(spacing: 4 * scale) {
                    Image(systemName: "eye.fill").scaledFont(.body)
                    if images.count > 1 { Image(systemName: "chevron.forward").scaledFont(.caption2.weight(.semibold)) }
                }
                .foregroundStyle(.tint)
                .frame(width: metrics.action, height: max(44, metrics.edge))
                .contentShape(.rect)
            }
            .appButtonFeedback()
            .accessibilityLabel(images.count == 1 ? Text("View image") : Text("View all \(images.count) images"))
            .accessibilityIdentifier("viewed-photo-overview")
        }
        .padding(.leading, metrics.inset)
        .padding(.vertical, metrics.inset)
        .background {
            PhotoBrackets()
                .stroke(.tint, style: StrokeStyle(lineWidth: 1.5 * scale, lineCap: .round))
                .padding(.trailing, metrics.action * 0.6)
                .flipsForRightToLeftLayoutDirection(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private func present(_ surface: PhotoGallery.Surface, at index: Int) {
        source?.present(PhotoGallery(images: images, index: index, surface: surface, anchors: anchors))
    }
}

private struct PhotoBrackets: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius = min(rect.height * 0.24, 20)
        let arm = radius * 1.25
        for direction: CGFloat in [1, -1] {
            let x = direction == 1 ? rect.minX : rect.maxX
            for sign: CGFloat in [1, -1] {
                let y = sign == 1 ? rect.minY : rect.maxY
                path.move(to: CGPoint(x: x + arm * direction, y: y))
                path.addCurve(to: CGPoint(x: x, y: y + radius * sign),
                              control1: CGPoint(x: x + 0.35 * radius * direction, y: y),
                              control2: CGPoint(x: x, y: y + 0.15 * radius * sign))
                path.addLine(to: CGPoint(x: x, y: direction == 1 ? rect.midY : rect.midY - 12 * sign))
            }
        }
        return path
    }
}

private struct GalleryThumbnail: View {
    let image: ViewedMedia
    let active: Bool
    @Environment(\.chatImageSource) private var source
    @State private var thumbnail: DecodedImage?
    @State private var failed = false

    var body: some View {
        let reference = source?.reference(for: image.url)
        ThumbnailSurface(image: thumbnail, failed: failed || reference == nil)
            .task(id: active ? reference : nil) {
                guard let source, let reference, active else { return }
                do {
                    let result = try await source.previews.thumbnail(reference, maxDimension: 192)
                    try Task.checkCancellation()
                    thumbnail = result
                    failed = result == nil
                } catch {
                    if !Task.isCancelled { failed = true }
                }
            }
    }
}

extension ViewedMedia {
    var url: URL { URL(fileURLWithPath: path) }
}
