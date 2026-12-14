import SwiftUI
import UIKit

@MainActor
final class GalleryAnchors {
    static let overflow = "overflow"
    private let views = NSMapTable<NSString, UIView>.strongToWeakObjects()

    func set(_ view: UIView, for key: String) {
        views.setObject(view, forKey: key as NSString)
    }

    func source(for key: String) -> UIView? {
        guard let view = views.object(forKey: key as NSString) ?? views.object(forKey: Self.overflow as NSString),
              let window = view.window, view.convert(view.bounds, to: window).intersects(window.bounds) else { return nil }
        return view
    }
}

extension View {
    func galleryAnchor(_ key: String, in anchors: GalleryAnchors) -> some View {
        background { GalleryAnchor(key: key, anchors: anchors).allowsHitTesting(false) }
    }
}

private struct GalleryAnchor: UIViewRepresentable {
    let key: String
    let anchors: GalleryAnchors
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ uiView: UIView, context: Context) { anchors.set(uiView, for: key) }
}

struct PhotoZoomPresenter: UIViewControllerRepresentable {
    let gallery: PhotoGallery?
    let anchors: GalleryAnchors?
    let source: ChatImageSource
    let closed: (PhotoGallery, Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeUIViewController(context: Context) -> Host { Host() }

    func updateUIViewController(_ host: Host, context: Context) {
        host.update(self)
    }

    static func dismantleUIViewController(_ host: Host, coordinator: ()) { host.stop() }

    final class Host: UIViewController {
        private var session: PhotoGallery?
        private var controller: PhotoController?
        private var request: PhotoZoomPresenter?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if let request { update(request) }
        }

        func update(_ request: PhotoZoomPresenter) {
            self.request = nil
            if session === request.gallery { return }
            if controller != nil { stop() }
            guard let gallery = request.gallery else { return }
            guard viewIfLoaded?.window != nil else {
                self.request = request
                return
            }
            var ancestor: UIViewController? = self
            while let host = ancestor {
                if host.presentedViewController != nil || host.isBeingDismissed {
                    Task { @MainActor in request.closed(gallery, false) }
                    return
                }
                ancestor = host.parent
            }
            session = gallery
            let viewer = GalleryViewer(gallery: gallery, source: request.source) { [weak self] overview in
                self?.controller?.openOverview = overview
                self?.controller?.dismiss(animated: !overview)
            }
            let photo = PhotoController(rootView: viewer)
            photo.modalPresentationStyle = .overFullScreen
            photo.view.backgroundColor = .black
            photo.finished = { [weak self, weak photo] in
                guard let self, let photo, controller === photo else { return }
                controller = nil
                session = nil
                self.request = nil
                request.closed(gallery, photo.openOverview)
            }
            if !request.reduceMotion, let anchors = request.anchors {
                let options = UIViewController.Transition.ZoomOptions()
                options.interactiveDismissShouldBegin = { $0.willBegin && !gallery.zoomed }
                photo.preferredTransition = .zoom(options: options) { _ in
                    anchors.source(for: gallery.images[gallery.index].rowID)
                }
            } else {
                photo.modalTransitionStyle = .crossDissolve
            }
            controller = photo
            present(photo, animated: true)
        }

        func stop() {
            controller?.finished = nil
            controller?.dismiss(animated: false)
            controller = nil
            session = nil
            request = nil
        }
    }

    private final class PhotoController: UIHostingController<GalleryViewer> {
        var openOverview = false
        var finished: (() -> Void)?

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if isBeingDismissed || presentingViewController == nil { finished?() }
        }
    }
}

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
