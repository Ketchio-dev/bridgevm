#if canImport(AppKit)
import CoreGraphics

/// Where the guest image sits in the display view: aspect fit and centred (the layer's
/// `.resizeAspect`, or `.center` at the backing scale for a frame of exactly the view's backing size,
/// which is the same rect), with its scale in view points per guest pixel. An app window's view shows only
/// `crop` of the image (guest pixels, FBLayerView.crop): that part is fitted the same way, so a view of the
/// crop's aspect maps its point p to guest pixel crop.origin + p × crop.size / view size, and the rest of the
/// image lies outside the view.
struct HvfDisplayFit: Equatable {
    /// The whole image, in view points.
    var rect: CGRect
    var scale: CGFloat
    /// The part of `rect` the view shows: all of it without a crop.
    var shown: CGRect
    private let fitted: CGRect
    private let imageEnd: CGPoint

    init?(viewSize: CGSize, imageSize: CGSize, crop: CGRect? = nil) {
        let part = crop ?? CGRect(origin: .zero, size: imageSize)
        guard viewSize.width.isFinite, viewSize.height.isFinite,
              imageSize.width.isFinite, imageSize.height.isFinite,
              viewSize.width > 0, viewSize.height > 0,
              imageSize.width > 0, imageSize.height > 0,
              part.origin.x.isFinite, part.origin.y.isFinite, part.size.width.isFinite, part.size.height.isFinite,
              part.size.width > 0, part.size.height > 0 else { return nil }
        let sx = viewSize.width / part.width, sy = viewSize.height / part.height
        let scale = min(sx, sy)
        guard scale.isFinite, scale > 0 else { return nil }
        // Keep the fitting axis exact and divide last on the other. Rounding the scale first
        // can put the top of a 1280×800 frame at 45.00000000000003 instead of 45, losing that row.
        let displayed = CGSize(width: sx <= sy ? viewSize.width : viewSize.height * part.width / part.height,
                               height: sy <= sx ? viewSize.height : viewSize.width * part.height / part.width)
        guard displayed.width.isFinite, displayed.height.isFinite,
              displayed.width > 0, displayed.height > 0 else { return nil }
        let origin = CGPoint(
            x: (viewSize.width - displayed.width) / 2,
            y: (viewSize.height - displayed.height) / 2
        )
        fitted = CGRect(origin: origin, size: displayed)
        self.scale = scale
        let bounds = CGRect(origin: .zero, size: imageSize)
        if part == bounds {
            rect = fitted
            shown = fitted
            imageEnd = CGPoint(x: fitted.maxX, y: fitted.maxY)
            return
        }
        // Measure each edge from its own side of the crop. Keep the far edge for hit testing:
        // adding a wide image's width back to a negative origin can lose the exact fitted edge.
        let x = origin.x - part.minX * scale, y = origin.y - part.minY * scale
        imageEnd = CGPoint(x: fitted.maxX + (imageSize.width - part.maxX) * scale,
                           y: fitted.maxY + (imageSize.height - part.maxY) * scale)
        rect = CGRect(x: x, y: y, width: imageEnd.x - x, height: imageEnd.y - y)
        // Reject a crop merely touching the desktop before fractional scaling can create a sliver.
        let visible = part.intersection(bounds)
        guard !visible.isEmpty else { return nil }
        // Clip only the axes that actually cross a guest edge.
        shown = CGRect(x: max(origin.x, x), y: max(origin.y, y),
                       width: visible.width == part.width ? displayed.width : visible.width * scale,
                       height: visible.height == part.height ? displayed.height : visible.height * scale)
        guard !shown.isEmpty else { return nil }
    }

    /// The nearest point on the image: a drag past its edge goes on along the edge, as a real screen's edge stops
    /// the cursor there.
    func clamped(_ location: CGPoint) -> CGPoint {
        guard location.x.isFinite, location.y.isFinite else { return location }
        return CGPoint(x: min(max(location.x, rect.minX), imageEnd.x), y: min(max(location.y, rect.minY), imageEnd.y))
    }

    /// On the image, edges included: where pointer input goes to the guest. For a crop that is the whole image too,
    /// not only the part shown: AppKit sends a crop view points past its edge only while a button it took is held,
    /// and a Windows window dragged by its title bar moves ahead of its Mac window.
    func contains(_ location: CGPoint) -> Bool {
        location.x.isFinite && location.y.isFinite
            && location.x >= rect.minX && location.y >= rect.minY
            && location.x <= imageEnd.x && location.y <= imageEnd.y
    }

    /// On the part shown, edges included: where the guest's cursor is drawn instead of the Mac's.
    func shows(_ location: CGPoint) -> Bool {
        contains(location) && location.x >= fitted.minX && location.y >= fitted.minY
            && location.x <= fitted.maxX && location.y <= fitted.maxY
    }
}

/// A point on the guest's screen in its pixels, as Windows' own coordinates count them.
struct HvfGuestPixel: Equatable {
    var x: Int
    var y: Int
}

enum HvfDisplayCoordinates {
    /// The guest pixel under a view point on the image (crop included), else nil.
    static func guestPixel(location: CGPoint, viewSize: CGSize, imageSize: CGSize,
                           crop: CGRect? = nil) -> HvfGuestPixel? {
        guard let fit = HvfDisplayFit(viewSize: viewSize, imageSize: imageSize, crop: crop),
              fit.contains(location) else { return nil }
        // Use the fitting axis on both dimensions: the other one can end on a fractional point.
        let part = crop ?? CGRect(origin: .zero, size: imageSize)
        let fitsWidth = viewSize.width / part.width <= viewSize.height / part.height
        let pixels = fitsWidth ? part.width : part.height
        let points = fitsWidth ? viewSize.width : viewSize.height
        let x = (part.midX + (location.x - viewSize.width / 2) * pixels / points).rounded(.down)
        let y = (part.midY + (location.y - viewSize.height / 2) * pixels / points).rounded(.down)
        guard x.isFinite, y.isFinite else { return nil }
        return HvfGuestPixel(x: min(max(Int(x), 0), Int(imageSize.width) - 1),
                             y: min(max(Int(y), 0), Int(imageSize.height) - 1))
    }

    static func absolutePointer(
        location: CGPoint,
        viewSize: CGSize,
        imageSize: CGSize,
        crop: CGRect? = nil
    ) -> (x: UInt16, y: UInt16)? {
        guard let fit = HvfDisplayFit(viewSize: viewSize, imageSize: imageSize, crop: crop),
              fit.contains(location) else { return nil }
        // Normalise about the centre so the exact midpoint stays at 0.5 even with fractional bars.
        let maximum: CGFloat = 32_767
        let x = (maximum / 2 + (location.x - fit.rect.midX) / fit.rect.width * maximum).rounded()
        let y = (maximum / 2 + (location.y - fit.rect.midY) / fit.rect.height * maximum).rounded()
        guard x.isFinite, y.isFinite else { return nil }
        return (UInt16(clamping: Int(x)), UInt16(clamping: Int(y)))
    }
}
#endif
