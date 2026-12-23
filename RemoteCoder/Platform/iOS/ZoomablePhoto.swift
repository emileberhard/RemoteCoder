import SwiftUI
import UIKit

struct ZoomablePhoto: UIViewRepresentable {
    let image: UIImage
    let selected: Bool
    let gallery: PhotoGallery

    func makeUIView(context: Context) -> PhotoScrollView { PhotoScrollView(image: image) }

    func updateUIView(_ scroll: PhotoScrollView, context: Context) {
        if scroll.photo.image !== image { scroll.photo.image = image }
        scroll.gallery = selected ? gallery : nil
        if !selected, scroll.zoomScale != 1 { scroll.setZoomScale(1, animated: false) }
    }

    final class PhotoScrollView: UIScrollView, UIScrollViewDelegate {
        weak var gallery: PhotoGallery?
        fileprivate let photo: UIImageView
        private var lastSize = CGSize.zero

        init(image: UIImage) {
            photo = UIImageView(image: image)
            super.init(frame: .zero)
            photo.contentMode = .scaleAspectFit
            addSubview(photo)
            delegate = self
            maximumZoomScale = 8
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            let tap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { return nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != lastSize, bounds.width > 0, bounds.height > 0, let image = photo.image else { return }
            lastSize = bounds.size
            setZoomScale(1, animated: false)
            let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
            photo.frame = CGRect(x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale)
            contentSize = photo.frame.size
            centerPhoto()
        }

        private func centerPhoto() {
            let x = max(0, (bounds.width - photo.frame.width) / 2)
            let y = max(0, (bounds.height - photo.frame.height) / 2)
            contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            centerPhoto()
            gallery?.zoomed = zoomScale > minimumZoomScale + 0.01
        }

        @objc private func toggleZoom(_ tap: UITapGestureRecognizer) {
            if zoomScale > 1 { setZoomScale(1, animated: true); return }
            let point = tap.location(in: photo)
            let size = CGSize(width: bounds.width / 3, height: bounds.height / 3)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }
}
