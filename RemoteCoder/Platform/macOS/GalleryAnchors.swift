import SwiftUI

struct GalleryAnchors {
    static let overflow = "overflow"
}

extension View {
    func galleryAnchor(_ key: String, in anchors: GalleryAnchors) -> some View { self }
}
