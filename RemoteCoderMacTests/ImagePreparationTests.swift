import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import RemoteCoder

@MainActor
struct ImagePreparationTests {
    @Test func thumbnailsAreBoundedAndMalformedImagesHaveNoFullResolutionFallback() async throws {
        let data = try png(width: 1_200, height: 800)
        let thumbnail = try #require(try await ImagePreparation.shared.thumbnail(data: data, maxDimension: 120))
        #expect(thumbnail.encodableCGImage?.width == 120)
        #expect(thumbnail.encodableCGImage?.height == 80)
        #expect(try await ImagePreparation.shared.thumbnail(data: Data([0, 1, 2]), maxDimension: 120) == nil)
        #expect(try await ImagePreparation.shared.thumbnail(data: data, maxDimension: 0) == nil)
    }

    @Test func aCancelledDecodeDoesNotPerformWorkOrReturnAnImage() async {
        let task = Task { try await ImagePreparation.shared.thumbnail(data: Data([1]), maxDimension: 120) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    private func png(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
