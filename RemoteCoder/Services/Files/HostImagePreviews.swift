import Foundation
import ImageIO
import OSLog
import Synchronization
import UniformTypeIdentifiers

struct HostImagePreview: Sendable {
    let image: DecodedImage
    let pixelSize: CGSize

    let byteCount: Int
}

enum HostImagePreviewError: LocalizedError {
    case undecodable

    var errorDescription: String? { "This image could not be decoded." }
}

actor HostImagePreviews {
    nonisolated static let stripPixels = 192
    nonisolated static let overviewPixels = 768
    nonisolated static let maximumPixelSize = 1_600
    private static let cacheByteLimit = 48 << 20
    private static let previewLimit = 24
    private static let stripLimit = 64
    private nonisolated static let decodableTypes = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])
    private nonisolated static let rememberedExtensionLimit = 64
    private nonisolated static let previewableExtensions = Mutex<[String: Bool]>([:])

    private struct Key: Hashable, Sendable {
        let reference: HostFileReference
        let pixels: Int
    }

    private struct Cache: Sendable {
        var images: [Key: HostImagePreview] = [:]
        var recency: [Key] = []
        var pixelSizes: [HostFileReference: CGSize] = [:]
        var sizeRecency: [HostFileReference] = []
        var generation = 0

        mutating func store(_ preview: HostImagePreview, for key: Key) {
            let reference = key.reference
            if key.pixels == maximumPixelSize {
                pixelSizes[reference] = preview.pixelSize
                sizeRecency.removeAll { $0 == reference }
                sizeRecency.append(reference)
                if sizeRecency.count > 256 { pixelSizes.removeValue(forKey: sizeRecency.removeFirst()) }
            }
            images[key] = preview
            recency.removeAll { $0 == key }
            recency.append(key)
            var bytes = images.values.reduce(0) { $0 + $1.byteCount }
            let strip = key.pixels == stripPixels
            let limit = strip ? stripLimit : previewLimit
            let tier = recency.indices.filter { (recency[$0].pixels == stripPixels) == strip }
            if tier.count > limit, let oldest = tier.first,
               let evicted = images.removeValue(forKey: recency.remove(at: oldest)) {
                bytes -= evicted.byteCount
            }
            while bytes > cacheByteLimit {
                if let evicted = images.removeValue(forKey: recency.removeFirst()) { bytes -= evicted.byteCount }
            }
        }
    }

    private let access: any HostFileAccess
    private let reduced: (any ReducedImageSource)?
    private let logger = AppLogger(category: "HostFiles")
    private let cache = Mutex(Cache())
    private var queue: Task<Void, Never>?
    private var pendingCount = 0

    init(access: any HostFileAccess, reduced: (any ReducedImageSource)?) {
        self.access = access
        self.reduced = reduced
    }

    nonisolated static func canPreview(_ reference: HostFileReference) -> Bool {
        canPreview(name: reference.path)
    }

    nonisolated static func canPreview(name: String) -> Bool {
        let pathExtension = (name as NSString).pathExtension
        if let known = previewableExtensions.withLock({ $0[pathExtension] }) { return known }
        let isPreviewable = UTType(filenameExtension: pathExtension).map {
            $0.conforms(to: .pdf) || decodableTypes.contains($0.identifier)
        } ?? false
        previewableExtensions.withLock {
            if $0.count >= rememberedExtensionLimit { $0.removeAll() }
            $0[pathExtension] = isPreviewable
        }
        return isPreviewable
    }

    nonisolated func cached(_ reference: HostFileReference) -> HostImagePreview? {
        cache.withLock { $0.images[Key(reference: reference, pixels: Self.maximumPixelSize)] }
    }

    nonisolated func cachedThumbnail(_ reference: HostFileReference) -> HostImagePreview? {
        cache.withLock { state in
            state.images[Key(reference: reference, pixels: Self.overviewPixels)]
                ?? state.images[Key(reference: reference, pixels: Self.stripPixels)]
        }
    }

    nonisolated func releaseReusableCaches() {
        cache.withLock {
            $0.generation += 1
            $0.images.removeAll()
            $0.recency.removeAll()
        }
    }

    nonisolated func pixelSize(for reference: HostFileReference) -> CGSize? {
        cache.withLock { $0.pixelSizes[reference] }
    }

    func preview(_ reference: HostFileReference) async throws -> HostImagePreview {
        try await load(Key(reference: reference, pixels: Self.maximumPixelSize))
    }

    func thumbnail(_ reference: HostFileReference, maxDimension: Int) async throws -> DecodedImage? {
        try await load(Key(reference: reference, pixels: maxDimension)).image
    }

    func thumbnails(_ references: [HostFileReference?], pixels: Int) async -> [Int: HostImagePreview] {
        var previews: [Int: HostImagePreview] = [:]
        for (index, reference) in references.enumerated() {
            if Task.isCancelled { break }
            guard let reference else { continue }
            previews[index] = try? await load(Key(reference: reference, pixels: pixels))
        }
        return previews
    }

    private func load(_ key: Key) async throws -> HostImagePreview {
        try Task.checkCancellation()
        let (hit, generation) = cache.withLock { ($0.images[key], $0.generation) }
        if let hit { return hit }
        guard pendingCount < Self.previewLimit else { throw HostFileError.busy }
        pendingCount += 1
        let previous = queue
        let work = Task {
            defer { pendingCount -= 1 }
            await previous?.value
            try Task.checkCancellation()
            if let cached = cache.withLock({ $0.images[key] }) { return cached }
            let started = ContinuousClock.now
            let reference = key.reference
            do {
                let (preview, bytes) = if key.pixels < Self.maximumPixelSize,
                    let data = try await reduced?.reducedImage(reference, maxPixels: key.pixels) {
                    (try await Self.decode(data, pixels: key.pixels), Int64(data.count))
                } else {
                    try await original(reference, pixels: key.pixels)
                }
                try Task.checkCancellation()
                let count = cache.withLock { cache in
                    if generation == cache.generation { cache.store(preview, for: key) }
                    return cache.images.count
                }
                logger.notice("image preview loaded type=\(reference.diagnosticType) bytes=\(bytes) pixels=\(Int(preview.pixelSize.width))x\(Int(preview.pixelSize.height)) elapsed=\(started.elapsedMilliseconds)ms cached=\(count)")
                return preview
            } catch {
                if !(error is CancellationError) {
                    logger.error("image preview failed type=\(reference.diagnosticType) elapsed=\(started.elapsedMilliseconds)ms reason=\(error.diagnosticReason)")
                }
                throw error
            }
        }
        queue = Task { _ = await work.result }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private func original(_ reference: HostFileReference, pixels: Int) async throws -> (HostImagePreview, Int64) {
        let lease = try await access.open(reference: reference, containingDirectory: nil) { _ in }
        do {
            let preview = try await Self.decode(lease.url, pixels: pixels)
            await access.release(lease)
            return (preview, lease.metadata.bytes)
        } catch {
            await access.release(lease)
            throw error
        }
    }

    @concurrent
    private static func decode(_ url: URL, pixels: Int) async throws -> HostImagePreview {
        try Task.checkCancellation()
        let isPDF = UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true
        return try preview(isPDF ? firstPage(of: url, pixels: pixels) : thumbnail(of: CGImageSourceCreateWithURL(url as CFURL, sourceOptions), pixels: pixels))
    }

    @concurrent
    private static func decode(_ data: Data, pixels: Int) async throws -> HostImagePreview {
        try Task.checkCancellation()
        return try preview(thumbnail(of: CGImageSourceCreateWithData(data as CFData, sourceOptions), pixels: pixels))
    }

    private nonisolated static var sourceOptions: CFDictionary { [kCGImageSourceShouldCache: false] as CFDictionary }

    private nonisolated static func preview(_ image: CGImage?) throws -> HostImagePreview {
        guard let image else { throw HostImagePreviewError.undecodable }
        try Task.checkCancellation()
        return HostImagePreview(image: DecodedImage.make(cgImage: image),
                                pixelSize: CGSize(width: image.width, height: image.height),
                                byteCount: image.bytesPerRow * image.height)
    }

    private nonisolated static func thumbnail(of source: CGImageSource?, pixels: Int) -> CGImage? {
        guard let source else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private nonisolated static func firstPage(of url: URL, pixels: Int) -> CGImage? {
        guard let page = CGPDFDocument(url as CFURL)?.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        let size = page.rotationAngle % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        let scale = CGFloat(pixels) / max(size.width, size.height, 1)
        let width = Int((size.width * scale).rounded()), height = Int((size.height * scale).rounded())
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            return nil
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size),
                                                     rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }
}
