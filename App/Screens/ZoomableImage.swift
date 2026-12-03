import SwiftUI
import UIKit

/// Pinch-to-zoom image, up to 2 photo pixels per screen pixel, double tap toggles fit / 100%. Swiping left or right
/// (when not zoomed in) asks for the next or previous photo, which slides in.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    var onSwipe: ((Int) -> Bool)? = nil         // +1: the next photo, -1: the previous; false: there is none
    var onZoomIn: (() -> Void)? = nil           // zoomed in past fitting the screen

    func makeUIView(context: Context) -> UIScrollView {
        let sv = UIScrollView()
        sv.delegate = context.coordinator
        sv.showsVerticalScrollIndicator = false
        sv.showsHorizontalScrollIndicator = false
        sv.backgroundColor = .black
        sv.contentInsetAdjustmentBehavior = .never
        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFit
        iv.layer.magnificationFilter = max(image.size.width, image.size.height) * image.scale > 1200 ? .nearest : .linear
        sv.addSubview(iv)
        context.coordinator.imageView = iv
        let dbl = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        dbl.numberOfTapsRequired = 2
        sv.addGestureRecognizer(dbl)
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.swipe(_:)))
            swipe.direction = direction
            swipe.delegate = context.coordinator
            sv.addGestureRecognizer(swipe)
        }
        return sv
    }

    func updateUIView(_ sv: UIScrollView, context: Context) {
        context.coordinator.onSwipe = onSwipe
        context.coordinator.onZoomIn = onZoomIn
        guard let iv = context.coordinator.imageView else { return }
        if iv.image !== image {
            if let from = context.coordinator.slideFrom {         // a swipe: the new photo slides in
                let t = CATransition()
                t.type = .push
                t.subtype = from
                t.duration = 0.25
                t.timingFunction = CAMediaTimingFunction(name: .easeOut)
                sv.layer.add(t, forKey: "swipe")
                context.coordinator.slideFrom = nil
            }
            // pixels as rendered when zoomed in on the photo; smooth for its thumbnail, shown while it loads
            iv.layer.magnificationFilter = max(image.size.width, image.size.height) * image.scale > 1200 ? .nearest : .linear
            context.coordinator.show(image, in: sv)
        }
        DispatchQueue.main.async { context.coordinator.layout(sv, reset: false) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        weak var imageView: UIImageView?
        var onSwipe: ((Int) -> Bool)?
        var onZoomIn: (() -> Void)?
        var slideFrom: CATransitionSubtype?          // set by a swipe, used by the next image change
        private var laidOutFor: CGSize = .zero

        func layout(_ sv: UIScrollView, reset: Bool) {
            guard let iv = imageView, let img = iv.image, sv.bounds.width > 0 else { return }
            if !reset && laidOutFor == sv.bounds.size { return }
            laidOutFor = sv.bounds.size
            let fit = min(sv.bounds.width / img.size.width, sv.bounds.height / img.size.height)
            // lay the image out at zoom 1 (identity transform) before applying the limits, which may exclude 1
            sv.minimumZoomScale = 1
            sv.maximumZoomScale = 1
            sv.zoomScale = 1
            iv.transform = .identity
            iv.frame = CGRect(origin: .zero, size: img.size)
            sv.contentSize = img.size
            sv.minimumZoomScale = fit
            sv.maximumZoomScale = max(fit * 1.01, 2 / UIScreen.main.scale)
            sv.zoomScale = fit
            center(sv)
        }

        /// A new image: the same size keeps the view as it is; the same photo at another size (a quick look replaced by
        /// the full one) keeps the same part on screen at the same size; anything else starts fitted.
        func show(_ image: UIImage, in sv: UIScrollView) {
            guard let iv = imageView else { return }
            let old = iv.image?.size ?? .zero, new = image.size
            iv.image = image
            if old == new { return }
            let samePhoto = old.width > 0 && abs(old.width / old.height - new.width / new.height) < 0.01
            guard samePhoto, sv.zoomScale > sv.minimumZoomScale * 1.01 else { layout(sv, reset: true); return }
            let k = old.width / new.width, zoom = sv.zoomScale * k
            let mid = CGPoint(x: (sv.contentOffset.x + sv.bounds.width / 2) / sv.zoomScale / old.width,
                              y: (sv.contentOffset.y + sv.bounds.height / 2) / sv.zoomScale / old.height)
            layout(sv, reset: true)
            sv.zoomScale = min(max(zoom, sv.minimumZoomScale), sv.maximumZoomScale)
            center(sv)
            let maxX = max(0, sv.contentSize.width - sv.bounds.width), maxY = max(0, sv.contentSize.height - sv.bounds.height)
            sv.contentOffset = CGPoint(x: min(max(mid.x * new.width * sv.zoomScale - sv.bounds.width / 2, 0), maxX),
                                       y: min(max(mid.y * new.height * sv.zoomScale - sv.bounds.height / 2, 0), maxY))
        }

        func center(_ sv: UIScrollView) {
            guard let iv = imageView else { return }
            let dx = max(0, (sv.bounds.width - iv.frame.width) / 2), dy = max(0, (sv.bounds.height - iv.frame.height) / 2)
            sv.contentInset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { center(scrollView) }
        func scrollViewDidEndZooming(_ sv: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            if scale > sv.minimumZoomScale * 1.01 { onZoomIn?() }
        }

        @objc func swipe(_ g: UISwipeGestureRecognizer) {
            guard let sv = g.view as? UIScrollView else { return }
            let by = g.direction == .left ? 1 : -1
            slideFrom = by > 0 ? .fromRight : .fromLeft
            guard onSwipe?(by) != true else { return }
            slideFrom = nil                          // no photo that way: a little bounce
            let dx: CGFloat = by > 0 ? -28 : 28
            UIView.animate(withDuration: 0.1, animations: { sv.transform = CGAffineTransform(translationX: dx, y: 0) }) { _ in
                UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.55, initialSpringVelocity: 0,
                               animations: { sv.transform = .identity })
            }
        }

        /// Swipes only when the photo fits the screen; zoomed in, a drag moves around the photo.
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard g is UISwipeGestureRecognizer, let sv = g.view as? UIScrollView else { return true }
            return sv.zoomScale <= sv.minimumZoomScale * 1.01
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            guard let sv = g.view as? UIScrollView, let iv = imageView else { return }
            let full = 1 / UIScreen.main.scale        // 1 photo pixel per screen pixel
            if sv.zoomScale > sv.minimumZoomScale * 1.01 {
                sv.setZoomScale(sv.minimumZoomScale, animated: true)
            } else {
                let p = g.location(in: iv)
                let w = sv.bounds.width / full, h = sv.bounds.height / full
                sv.zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
            }
        }
    }
}
