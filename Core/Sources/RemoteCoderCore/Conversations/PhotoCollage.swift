import CoreGraphics
import Foundation

enum PhotoCollage {
    static let pageSize = 12

    @concurrent
    static func frames(aspects: [CGFloat], in size: CGSize, gap: CGFloat) async -> [CGRect] {
        guard !aspects.isEmpty, size.width > 0, size.height > 0 else { return [] }
        precondition(aspects.count <= pageSize)
        let spacing = min(gap, min(size.width, size.height) / CGFloat(aspects.count * 2))
        var best: [CGRect] = []
        var bestScore: CGFloat = 0

        for vertical in [false, true] {
            let width = vertical ? size.height : size.width
            let height = vertical ? size.width : size.height
            let ratios = aspects.map { aspect -> CGFloat in
                let fitted = min(3, max(1 / 3, aspect))
                return vertical ? 1 / fitted : fitted
            }
            var bands: [(indices: Range<Int>, height: CGFloat, ratio: CGFloat)] = []
            func evaluate(_ total: CGFloat) {
                let gaps = CGFloat(bands.count - 1) * spacing
                let scale = min(1, (height - gaps) / total)
                var area: CGFloat = 0
                var shortest: CGFloat = 44
                for band in bands {
                    let h = band.height * scale
                    area += h * h * band.ratio
                    for i in band.indices { shortest = min(shortest, h, h * ratios[i]) }
                }
                let score = area * shortest * shortest
                guard score > bestScore else { return }
                bestScore = score
                best.removeAll(keepingCapacity: true)
                var y = (height - total * scale - gaps) / 2
                for band in bands {
                    let h = band.height * scale
                    var x = (width - h * band.ratio - CGFloat(band.indices.count - 1) * spacing) / 2
                    for i in band.indices {
                        let w = h * ratios[i]
                        best.append(vertical ? CGRect(x: y, y: x, width: h, height: w) : CGRect(x: x, y: y, width: w, height: h))
                        x += w + spacing
                    }
                    y += h + spacing
                }
            }
            func partition(from start: Int, total: CGFloat) {
                var sum: CGFloat = 0
                for end in start..<ratios.count {
                    sum += ratios[end]
                    if bands.count == 3 && end + 1 < ratios.count { continue }
                    let h = (width - CGFloat(end - start) * spacing) / sum
                    bands.append((start..<(end + 1), h, sum))
                    if end + 1 == ratios.count { evaluate(total + h) }
                    else { partition(from: end + 1, total: total + h) }
                    bands.removeLast()
                }
            }
            if Task.isCancelled { return [] }
            partition(from: 0, total: 0)
        }
        return best
    }
}
