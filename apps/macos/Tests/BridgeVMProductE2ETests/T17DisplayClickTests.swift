import XCTest
@testable import BridgeVMProductE2E

final class T17DisplayClickTests: XCTestCase {
    private let frame = CGRect(x: 100, y: 50, width: 1280, height: 800)
    private let centre = CGPoint(x: 0.5, y: 0.5)
    private var ready: T17DisplayClick.Target { .init(value: "1920 by 1080 pixels", focused: true, frame: frame) }

    func testClickNeedsAPresentedFrameInTheFocusedWindow() {
        for target: T17DisplayClick.Target in [
            .init(value: "Waiting for Windows to show a picture", focused: true, frame: frame),
            .init(value: nil, focused: true, frame: frame), .init(value: "0 by 600 pixels", focused: true, frame: frame),
            .init(value: "1920 by 1080 pixels", focused: false, frame: frame),
            .init(value: "1920 by 1080 pixels", focused: true, frame: nil),
            .init(value: "1920 by 1080 pixels", focused: true, frame: .zero)] {
            XCTAssertNil(T17DisplayClick.point(for: target), "\(target)")
        }
        XCTAssertEqual(T17DisplayClick.point(for: ready), CGPoint(x: 740, y: 450))
        // A 4:3 guest in a 1280x800 surface is 1066.7 wide with a 106.7-point bar on each side.
        let beside = T17DisplayClick.point(for: .init(value: "800 by 600 pixels", focused: true, frame: frame), at: CGPoint(x: 0.04, y: 0.5))
        XCTAssertEqual(beside?.x ?? 0, 100 + 106.6667 + 0.04 * 1066.6667, accuracy: 0.01)
    }

    private func click(readTakes: TimeInterval = 0, frameAfter: Int = 0, cover: String? = nil) -> (posted: [CGPoint], error: T17Blocker?) {
        var clock = Date(timeIntervalSince1970: 0), reads = 0, posted: [CGPoint] = []
        do {
            try T17DisplayClick.click(at: centre, timeout: 1, read: {
                reads += 1; clock += readTakes
                return reads > frameAfter ? self.ready : nil
            }, post: { posted.append($0); return true }, now: { clock }, pause: { clock += 0.25 }, coveredBy: { _ in cover })
            return (posted, nil)
        } catch { return (posted, error as? T17Blocker) }
    }

    func testClickWaitsForAFrameAndPostsOnceBeforeTheDeadlineAndOnlyOnBridgeVM() {
        XCTAssertEqual(click(frameAfter: 2).posted, [CGPoint(x: 740, y: 450)])
        XCTAssertTrue(click(readTakes: 1).posted.isEmpty, "a read that ends at the deadline does not click")
        let missing = click(frameAfter: 9)
        XCTAssertTrue(missing.posted.isEmpty)
        XCTAssertEqual(missing.error?.detail, "guest display surface did not present a frame in the focused window")
        let covered = click(cover: "Tart")
        XCTAssertTrue(covered.posted.isEmpty)
        XCTAssertEqual(covered.error, T17Blocker(code: "display-covered",
            detail: "another app's window (Tart) covers the guest display; click withheld"))
    }

    func testTopOwnerIsTheFrontmostWindowUnderThePoint() {
        func window(_ pid: Int, _ name: String, _ rect: CGRect, alpha: Double = 1, layer: Int = 0) -> [String: Any] {
            [kCGWindowOwnerPID as String: pid, kCGWindowOwnerName as String: name, kCGWindowAlpha as String: alpha,
             kCGWindowBounds as String: rect.dictionaryRepresentation, kCGWindowLayer as String: layer]
        }
        let point = CGPoint(x: 740, y: 450), app: pid_t = 42
        let behind = window(42, "BridgeVM", CGRect(x: 100, y: 50, width: 1280, height: 800))
        XCTAssertNil(T17DisplayClick.topOwner(at: point, pid: app, windows: [behind]))
        XCTAssertEqual(T17DisplayClick.topOwner(at: point, pid: app,
            windows: [window(7, "Tart", CGRect(x: 600, y: 400, width: 400, height: 300)), behind]), "Tart")
        XCTAssertNil(T17DisplayClick.topOwner(at: point, pid: app,
            windows: [window(7, "Overlay", CGRect(x: 0, y: 0, width: 4000, height: 3000), alpha: 0), behind]))
        XCTAssertNil(T17DisplayClick.topOwner(at: point, pid: app,
            windows: [window(7, "Elsewhere", CGRect(x: 0, y: 0, width: 50, height: 50)), behind]))
        // A macOS 27 window list: system full-screen
        // windows above the app's window must not count as covering it.
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        XCTAssertNil(T17DisplayClick.topOwner(at: point, pid: app, windows: [
            window(1, "Window Server", CGRect(x: 0, y: 0, width: 1920, height: 30), layer: 24),
            window(2, "알림 센터", screen, layer: 21), window(3, "Dock", screen, layer: 20), behind]))
        XCTAssertEqual(T17DisplayClick.topOwner(at: point, pid: app, windows: [
            window(3, "Dock", screen, layer: 20), window(7, "Tart", screen), behind]), "Tart")
        // A floating panel (layer 3) over the display takes the click.
        XCTAssertEqual(T17DisplayClick.topOwner(at: point, pid: app, windows: [
            window(2, "알림 센터", screen, layer: 21),
            window(9, "Passwords", CGRect(x: 524, y: 382, width: 480, height: 228), layer: 3), behind]), "Passwords")
    }
}
