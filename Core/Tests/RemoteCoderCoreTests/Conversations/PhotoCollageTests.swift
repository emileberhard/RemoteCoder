import CoreGraphics
import Foundation
import Testing
@testable import RemoteCoderCore

struct PhotoCollageTests {
    @Test(arguments: [CGSize(width: 336, height: 660), CGSize(width: 762, height: 282)])
    func collagePreservesOrderAspectAndGaps(in size: CGSize) async {
        let cases: [[CGFloat]] = [
            [0.46, 0.46], [1.5, 0.61, 0.67, 1.5, 1.5], [1 / 6, 6, 1],
            [1.5, 1.5, 0.67, 0.61, 1.5, 1.68, 1.5, 1.5, 1.5, 1.5, 0.66, 1.5]
        ]
        for ratios in cases {
            let frames = await PhotoCollage.frames(aspects: ratios, in: size, gap: 6)
            #expect(frames.count == ratios.count)
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: -0.01, dy: -0.01)
            for (index, frame) in frames.enumerated() {
                #expect(bounds.contains(frame))
                #expect(min(frame.width, frame.height) >= 44)
                #expect(abs(frame.width / frame.height - max(1 / 3, min(3, ratios[index]))) < 0.001)
                for other in frames.prefix(index) {
                    #expect(!frame.insetBy(dx: -5.99, dy: -5.99).intersects(other))
                }
            }
        }
    }
}
