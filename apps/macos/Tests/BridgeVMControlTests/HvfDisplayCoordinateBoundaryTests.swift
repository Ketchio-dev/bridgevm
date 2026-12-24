#if canImport(AppKit)
import CoreGraphics
import XCTest
@testable import BridgeVMControl

final class HvfDisplayCoordinateBoundaryTests: XCTestCase {
    /// A Finder drop's point in guest pixels: the aspect-fitted image, an app window's crop, and nothing past
    /// the image.
    func testADropPointIsTheGuestPixelUnderIt() {
        let image = CGSize(width: 1280, height: 800)
        func pixel(_ x: CGFloat, _ y: CGFloat, view: CGSize, crop: CGRect? = nil) -> HvfGuestPixel? {
            HvfDisplayCoordinates.guestPixel(location: CGPoint(x: x, y: y), viewSize: view, imageSize: image,
                                             crop: crop)
        }
        let half = CGSize(width: 640, height: 400)
        XCTAssertEqual(pixel(320, 200, view: half), HvfGuestPixel(x: 640, y: 400))
        XCTAssertEqual(pixel(640, 400, view: half), HvfGuestPixel(x: 1279, y: 799))
        // Letterboxed: a 640x500 view shows the image 50 points down.
        let tall = CGSize(width: 640, height: 500)
        XCTAssertEqual(pixel(0.4, 50, view: tall), HvfGuestPixel(x: 0, y: 0))
        XCTAssertNil(pixel(10, 20, view: tall))
        // An app window shows the crop 100,50 400x300 at 1:1.
        let crop = CGRect(x: 100, y: 50, width: 400, height: 300)
        XCTAssertEqual(pixel(10, 20, view: CGSize(width: 400, height: 300), crop: crop), HvfGuestPixel(x: 110, y: 70))
    }

    func testLetterboxedCenterIsTheSameForPointerAndDropAfterResize() {
        // The previous 1280×800-point view requested a 1600×1000 frame at 125%.
        let view = CGSize(width: 806, height: 1016), image = CGSize(width: 1600, height: 1000)
        let center = CGPoint(x: 403, y: 508)
        let pointer = HvfDisplayCoordinates.absolutePointer(location: center, viewSize: view, imageSize: image)
        XCTAssertEqual(pointer?.x, 16_384)
        XCTAssertEqual(pointer?.y, 16_384)
        XCTAssertEqual(HvfDisplayCoordinates.guestPixel(location: center, viewSize: view, imageSize: image),
                       HvfGuestPixel(x: 800, y: 500))
    }

    func testResizedCropKeepsTheSharedGuestEdgesExact() throws {
        let image = CGSize(width: 3024, height: 1964)
        let crop = CGRect(x: 274, y: 643, width: 2750, height: 1321) // flush right and bottom
        for view in [CGSize(width: 725, height: 978), CGSize(width: 1600, height: 480.5),
                     CGSize(width: 603, height: 978), CGSize(width: 1512, height: 400)] {
            let fit = try XCTUnwrap(HvfDisplayFit(viewSize: view, imageSize: image, crop: crop))
            let fitted = try XCTUnwrap(HvfDisplayFit(viewSize: view, imageSize: crop.size)).rect
            XCTAssertEqual(fit.shown, fitted)
            let corner = CGPoint(x: fitted.maxX, y: fitted.maxY)
            XCTAssertTrue(fit.shows(corner))
            let at = HvfDisplayCoordinates.absolutePointer(location: corner, viewSize: view, imageSize: image, crop: crop)
            XCTAssertEqual(at?.x, 32_767)
            XCTAssertEqual(at?.y, 32_767)
            for past in [CGPoint(x: corner.x.nextUp, y: corner.y), CGPoint(x: corner.x, y: corner.y.nextUp)] {
                XCTAssertFalse(fit.shows(past))
                XCTAssertFalse(fit.contains(past))
                XCTAssertEqual(fit.clamped(past), corner)
            }
        }
        // A window partly off the left of the desktop still shares its bottom edge.
        let view = CGSize(width: 1003.5, height: 978)
        let overhang = CGRect(x: -25, y: 643, width: 3049, height: 1321)
        let fit = try XCTUnwrap(HvfDisplayFit(viewSize: view, imageSize: image, crop: overhang))
        XCTAssertFalse(fit.contains(CGPoint(x: 0, y: 489)))
        XCTAssertEqual(fit.shown.height, view.width * overhang.height / overhang.width)
        let outside = crop.offsetBy(dx: -image.width, dy: 0)
        XCTAssertNil(HvfDisplayFit(viewSize: CGSize(width: 403, height: 978), imageSize: image, crop: outside))
    }

    func testNonfiniteCoordinatesAndDimensionsAreRejected() {
        for invalid in [CGFloat.nan, .infinity, -.infinity] {
            for component in 0..<6 {
                var point = CGPoint(x: 50, y: 50)
                var view = CGSize(width: 100, height: 100)
                var image = view
                switch component {
                case 0: point.x = invalid
                case 1: point.y = invalid
                case 2: view.width = invalid
                case 3: view.height = invalid
                case 4: image.width = invalid
                default: image.height = invalid
                }
                XCTAssertNil(HvfDisplayCoordinates.absolutePointer(location: point, viewSize: view, imageSize: image))
            }
        }
    }

    func testUnderflowedDisplayDimensionsAreRejected() {
        let tiny = CGFloat.leastNonzeroMagnitude
        XCTAssertNil(HvfDisplayCoordinates.absolutePointer(
            location: .zero, viewSize: CGSize(width: tiny, height: tiny),
            imageSize: CGSize(width: 1_000, height: 1_000)))
        XCTAssertNil(HvfDisplayCoordinates.absolutePointer(
            location: CGPoint(x: 500, y: 500), viewSize: CGSize(width: 1_000, height: 1_000),
            imageSize: CGSize(width: .greatestFiniteMagnitude, height: tiny)))
    }

    func testRepresentableExtremeSizesStillMapTheCenter() {
        for size in [CGFloat.leastNormalMagnitude, .greatestFiniteMagnitude, 1_000] {
            let result = HvfDisplayCoordinates.absolutePointer(
                location: CGPoint(x: size / 2, y: size / 2),
                viewSize: CGSize(width: size, height: size), imageSize: CGSize(width: size, height: size))
            XCTAssertEqual(result?.x, 16_384)
            XCTAssertEqual(result?.y, 16_384)
        }
    }
}
#endif
