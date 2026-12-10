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

    init?(viewSize: CGSize, imageSize: CGSize, crop: CGRect? = nil) {
        let part = crop ?? CGRect(origin: .zero, size: imageSize)
        guard viewSize.width.isFinite, viewSize.height.isFinite,
              imageSize.width.isFinite, imageSize.height.isFinite,
              viewSize.width > 0, viewSize.height > 0,
              imageSize.width > 0, imageSize.height > 0,
              part.origin.x.isFinite, part.origin.y.isFinite, part.size.width.isFinite, part.size.height.isFinite,
              part.size.width > 0, part.size.height > 0 else { return nil }
        let scale = min(viewSize.width / part.size.width, viewSize.height / part.size.height)
        let displayed = CGSize(width: part.size.width * scale, height: part.size.height * scale)
        guard displayed.width.isFinite, displayed.height.isFinite,
              displayed.width > 0, displayed.height > 0 else { return nil }
        let origin = CGPoint(
            x: (viewSize.width - displayed.width) / 2,
            y: (viewSize.height - displayed.height) / 2
        )
        let image = CGRect(x: origin.x - part.origin.x * scale, y: origin.y - part.origin.y * scale,
                           width: imageSize.width * scale, height: imageSize.height * scale)
        // A crop past the image's edge shows nothing there that input could reach.
        let shown = crop == nil ? image : CGRect(origin: origin, size: displayed).intersection(image)
        guard !shown.isEmpty else { return nil }
        self.rect = image
        self.scale = scale
        self.shown = shown
    }

    /// The nearest point on the image: a drag past its edge goes on along the edge, as a real screen's edge stops
    /// the cursor there.
    func clamped(_ location: CGPoint) -> CGPoint {
        guard location.x.isFinite, location.y.isFinite else { return location }
        return CGPoint(x: min(max(location.x, rect.minX), rect.maxX), y: min(max(location.y, rect.minY), rect.maxY))
    }

    /// On the image, edges included: where pointer input goes to the guest. For a crop that is the whole image too,
    /// not only the part shown: AppKit sends a crop view points past its edge only while a button it took is held,
    /// and a Windows window dragged by its title bar moves ahead of its Mac window.
    func contains(_ location: CGPoint) -> Bool {
        location.x.isFinite && location.y.isFinite
            && location.x >= rect.minX && location.y >= rect.minY
            && location.x <= rect.maxX && location.y <= rect.maxY
    }

    /// On the part shown, edges included: where the guest's cursor is drawn instead of the Mac's.
    func shows(_ location: CGPoint) -> Bool {
        location.x.isFinite && location.y.isFinite
            && location.x >= shown.minX && location.y >= shown.minY
            && location.x <= shown.maxX && location.y <= shown.maxY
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
        let x = ((location.x - fit.rect.minX) / fit.scale).rounded(.down)
        let y = ((location.y - fit.rect.minY) / fit.scale).rounded(.down)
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
        let x = ((location.x - fit.rect.minX) / fit.rect.width * 32_767).rounded()
        let y = ((location.y - fit.rect.minY) / fit.rect.height * 32_767).rounded()
        guard x.isFinite, y.isFinite else { return nil }
        return (UInt16(clamping: Int(x)), UInt16(clamping: Int(y)))
    }
}
#endif
