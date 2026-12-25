#if canImport(AppKit)
import AppKit
import IOSurface
import XCTest
@testable import BridgeVMControl

/// App windows: views of one session that show a crop of its guest frame (FBLayerView.crop), all fed by the
/// session's frame source.
@MainActor
final class HvfFramebufferCropTests: XCTestCase, HvfLegacyPasteFixture {
    private let image = CGSize(width: 1000, height: 800)

    /// One guest pixel per view point, and two (a Retina window over a guest in backing pixels).
    func testACropMapsViewPointsToItsGuestPixels() throws {
        for (crop, view) in [(CGRect(x: 100, y: 50, width: 400, height: 300), CGSize(width: 400, height: 300)),
                             (CGRect(x: 100, y: 50, width: 800, height: 600), CGSize(width: 400, height: 300))] {
            let pixelsPerPoint = crop.width / view.width
            for local in [CGPoint(x: 0, y: 0), CGPoint(x: 123, y: 77), CGPoint(x: 400, y: 300)] {
                let guest = CGPoint(x: crop.minX + local.x * pixelsPerPoint, y: crop.minY + local.y * pixelsPerPoint)
                let mapped = try XCTUnwrap(HvfDisplayCoordinates.absolutePointer(
                    location: local, viewSize: view, imageSize: image, crop: crop), "\(local)")
                XCTAssertEqual(mapped.x, UInt16((guest.x / image.width * 32_767).rounded()), "\(crop) \(local)")
                XCTAssertEqual(mapped.y, UInt16((guest.y / image.height * 32_767).rounded()), "\(crop) \(local)")
            }
            // Past the view's edge (only a held drag gets there) the pointer goes on over the guest image: a Windows
            // window dragged by its title bar moves before its Mac window follows. Past the image it stops at the edge.
            for outside in [CGPoint(x: 401, y: 10), CGPoint(x: 10, y: -1)] {
                let guest = CGPoint(x: crop.minX + outside.x * pixelsPerPoint, y: crop.minY + outside.y * pixelsPerPoint)
                let mapped = try XCTUnwrap(HvfDisplayCoordinates.absolutePointer(
                    location: outside, viewSize: view, imageSize: image, crop: crop), "\(outside)")
                XCTAssertEqual(mapped.x, UInt16((guest.x / image.width * 32_767).rounded()), "\(crop) \(outside)")
                XCTAssertEqual(mapped.y, UInt16((guest.y / image.height * 32_767).rounded()), "\(crop) \(outside)")
            }
            let fit = try XCTUnwrap(HvfDisplayFit(viewSize: view, imageSize: image, crop: crop))
            XCTAssertEqual(fit.clamped(CGPoint(x: -2000, y: 200)), CGPoint(x: -crop.minX / pixelsPerPoint, y: 200))
            XCTAssertEqual(fit.scale, 1 / pixelsPerPoint, "scroll and the cursor's size use it")
        }
    }

    func testACropPastTheImageEdgeSendsOnlyPointsOnTheImage() throws {
        let crop = CGRect(x: 900, y: 700, width: 200, height: 200), view = CGSize(width: 200, height: 200)
        let corner = try XCTUnwrap(HvfDisplayCoordinates.absolutePointer(
            location: CGPoint(x: 100, y: 100), viewSize: view, imageSize: image, crop: crop))
        XCTAssertEqual([corner.x, corner.y], [32_767, 32_767])
        XCTAssertNil(HvfDisplayCoordinates.absolutePointer(location: CGPoint(x: 150, y: 50), viewSize: view,
                                                           imageSize: image, crop: crop))
    }

    func testTheLayerShowsTheCropsPartOfTheFrame() {
        XCTAssertEqual(FBLayerView.contentsRect(crop: CGRect(x: 100, y: 50, width: 400, height: 300), imageSize: image),
                       CGRect(x: 0.1, y: 0.0625, width: 0.4, height: 0.375))
        XCTAssertEqual(FBLayerView.contentsRect(crop: nil, imageSize: image), CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertEqual(FBLayerView.contentsRect(crop: CGRect(x: 1, y: 1, width: 1, height: 1), imageSize: .zero),
                       CGRect(x: 0, y: 0, width: 1, height: 1), "no frame yet")
    }

    func testTheCaretAndTheGuestCursorSitWhereTheCropShowsThem() throws {
        let crop = CGRect(x: 100, y: 50, width: 800, height: 600), view = CGSize(width: 400, height: 300)
        XCTAssertEqual(HvfGuestCaret.viewRect(CGRect(x: 300, y: 250, width: 2, height: 20), viewSize: view,
                                              imageSize: image, crop: crop),
                       CGRect(x: 100, y: 100, width: 1, height: 10))
        let fit = HvfDisplayFit(viewSize: view, imageSize: image, crop: crop)
        let cursor = HvfGuestCursorState(serial: 1, visible: true, shapeThisBoot: true, x: 300, y: 250,
                                         hotX: 0, hotY: 0, width: 32, height: 32)
        let decide = { (key: Bool, pointer: CGPoint?) in
            HvfGuestCursorPresentation.decide(cursor: cursor, keyWindow: key, pointer: pointer, fit: fit, imageSize: self.image)
        }
        XCTAssertEqual(decide(false, nil).sprite, CGRect(x: 100, y: 100, width: 16, height: 16))
        XCTAssertTrue(decide(true, CGPoint(x: 10, y: 10)).pointer == .guestImage)
        XCTAssertFalse(decide(true, CGPoint(x: 10, y: -10)).pointer == .guestImage, "above the view: the Mac's arrow")
    }

    /// The VM window and an app window of one session: one copy of the frame, one surface, two layers.
    func testTwoViewsShowTheSameSurfaceFromOneCopy() throws {
        try withFrame { session, path in
            var made = 0
            session.frameSource.surfaces?.make = { made += 1; return HvfFramebufferSurfaces.surface(width: $0, height: $1) }
            let window = FBLayerView(session: session)
            let app = FBLayerView(session: session, crop: CGRect(x: 100, y: 50, width: 100, height: 50))
            defer { window.teardown(); app.teardown() }

            guard case .presented(sequence: 2, _, _) = window.refreshFrame(at: 0) else { return XCTFail("no frame") }
            let surface = try XCTUnwrap(window.layer?.contents) as AnyObject
            XCTAssertEqual(CFGetTypeID(surface), IOSurfaceGetTypeID())
            XCTAssertTrue(app.layer?.contents as AnyObject === surface)
            XCTAssertEqual(made, 1)
            XCTAssertEqual(session.frameSource.surfaces?.copied, HvfFramebufferDamage.whole(width: 200, height: 100))
            XCTAssertEqual(app.layer?.contentsRect, CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5))
            XCTAssertEqual(window.layer?.contentsRect, CGRect(x: 0, y: 0, width: 1, height: 1))
            XCTAssertTrue(app.guestInputAvailable)

            XCTAssertEqual(app.refreshFrame(at: 1), .repeated, "the frame shown is not read or copied again")
            XCTAssertEqual(made, 1)
            XCTAssertTrue(app.layer?.contents as AnyObject === surface)

            let late = FBLayerView(session: session, crop: CGRect(x: 0, y: 0, width: 10, height: 10))
            defer { late.teardown() }
            XCTAssertTrue(late.layer?.contents as AnyObject === surface, "a new app window shows the frame at once")
            XCTAssertEqual(made, 1)
        }
    }

    /// The VM window covered (or hidden while app windows show): a visible app window's ticks read frames, and
    /// with every window covered no link runs.
    func testACoveredVMWindowLeavesTheAppWindowReadingFrames() throws {
        final class Window: NSWindow {
            var covered = false
            override var occlusionState: NSWindow.OcclusionState { covered ? [] : [.visible] }
        }
        try withFrame { session, path in
            let main = FBLayerView(session: session)
            let app = FBLayerView(session: session, crop: CGRect(x: 100, y: 50, width: 100, height: 50))
            let mainWindow = Window(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [],
                                    backing: .buffered, defer: true)
            let appWindow = Window(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: [],
                                   backing: .buffered, defer: true)
            mainWindow.contentView = main
            appWindow.contentView = app
            defer {
                mainWindow.contentView = nil; appWindow.contentView = nil
                main.teardown(); app.teardown()
            }
            XCTAssertTrue(main.displayLinkRuns && app.displayLinkRuns)
            guard case .presented = main.refreshFrame(at: 0) else { return XCTFail("no frame") }
            XCTAssertEqual(app.refreshFrame(at: 0), .repeated, "the VM window's ticks read frames")

            try Self.writeFrame(path, sequence: 4)
            mainWindow.covered = true
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: mainWindow)
            XCTAssertFalse(main.displayLinkRuns)
            guard case .presented(sequence: 4, _, _) = app.refreshFrame(at: 1) else { return XCTFail("no new frame") }
            XCTAssertTrue(main.layer?.contents as AnyObject === app.layer?.contents as AnyObject)

            appWindow.covered = true
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: appWindow)
            XCTAssertFalse(app.displayLinkRuns, "no visible window: nothing ticks")
        }
    }

    /// Clicks in an app window reach the guest pixel under them, and the window asks for no display size.
    func testAppWindowInputGoesToTheCropsGuestPixels() throws {
        try withFrame { session, _ in
            let view = FBLayerView(session: session, crop: CGRect(x: 100, y: 50, width: 100, height: 50))
            view.frame = NSRect(x: 0, y: 0, width: 100, height: 50)
            defer { view.teardown() }
            view.refreshFrame(at: 0)
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: 25, y: 25),
                    modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil, eventNumber: 0,
                    clickCount: 1, pressure: 1))
                type == .leftMouseDown ? view.mouseDown(with: event) : view.mouseUp(with: event)
            }
            let input = try String(contentsOf: URL(fileURLWithPath: session.config.evidenceDir)
                .appendingPathComponent("input.ctl"), encoding: .utf8)
            // Guest pixel (125, 75) of the 200x100 frame.
            XCTAssertEqual(input, "POINTER press:20479x24575\nPOINTER release:20479x24575\n")
        }
    }

    /// Windows' invisible resize border around an app window's visible frame is in the crop: the view masks it out and
    /// the window lets it be see-through, yet takes the clicks there, which reach the guest pixels under them, and the
    /// guest's cursor (Windows' resize arrows) shows there.
    func testTheResizeBorderIsSeeThroughButTakesThePointer() throws {
        try withFrame { session, _ in
            // Crop 20,10 60x40 of the 200x100 frame around the visible 27,10 46x33: 7 px of border left, right and
            // below it. The window is 120x80 points: two per guest pixel.
            let view = FBLayerView(session: session, crop: CGRect(x: 20, y: 10, width: 60, height: 40))
            view.visibleFrame = CGRect(x: 27, y: 10, width: 46, height: 33)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 80), styleMask: .borderless,
                                  backing: .buffered, defer: true)
            HvfAppMacNSWindow.showResizeBorder(window)
            window.contentView = view
            defer { window.contentView = nil; view.teardown() }
            XCTAssertFalse(window.isOpaque)
            XCTAssertEqual(window.backgroundColor, .clear)
            // Its default too: the getter cannot tell that showResizeBorder set it, as AppKit's click-through needs.
            XCTAssertFalse(window.ignoresMouseEvents)
            XCTAssertTrue(window.hasShadow)
            XCTAssertEqual(view.layer?.mask?.frame, CGRect(x: 14, y: 0, width: 92, height: 66), "only the visible frame")
            view.visibleFrame = view.crop
            XCTAssertNil(view.layer?.mask, "no border, no mask")
            view.visibleFrame = CGRect(x: 27, y: 10, width: 46, height: 33)
            XCTAssertEqual(view.layer?.mask?.frame, CGRect(x: 14, y: 0, width: 92, height: 66))

            view.refreshFrame(at: 0)
            let border = CGPoint(x: 4, y: 40) // guest pixel (22, 30), left of the visible frame
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: border, modifierFlags: [], timestamp: 1,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                type == .leftMouseDown ? view.mouseDown(with: event) : view.mouseUp(with: event)
            }
            let input = try String(contentsOf: URL(fileURLWithPath: session.config.evidenceDir)
                .appendingPathComponent("input.ctl"), encoding: .utf8)
            XCTAssertEqual(input, "POINTER press:3604x9830\nPOINTER release:3604x9830\n")
            let fit = HvfDisplayFit(viewSize: view.bounds.size, imageSize: CGSize(width: 200, height: 100), crop: view.crop)
            let cursor = HvfGuestCursorState(serial: 1, visible: true, shapeThisBoot: true, x: 22, y: 30, hotX: 0, hotY: 0,
                                             width: 32, height: 32)
            XCTAssertTrue(HvfGuestCursorPresentation.decide(cursor: cursor, keyWindow: true, pointer: border, fit: fit,
                                                            imageSize: CGSize(width: 200, height: 100)).pointer == .guestImage)
        }
    }

    func testACropViewInAVisibleWindowSendsNoDisplaySize() throws {
        final class Window: NSWindow {
            override var isVisible: Bool { true }
            override var occlusionState: NSWindow.OcclusionState { [.visible] }
        }
        try HvfFramebufferAvailabilityFixture.run { fixture, session, _, _ in
            let view = FBLayerView(session: session, crop: CGRect(x: 0, y: 0, width: 1, height: 1))
            let window = Window(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [],
                                backing: .buffered, defer: true)
            window.contentView = view
            defer { window.contentView = nil; view.teardown() }
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            view.viewDidEndLiveResize()
            let input = String(decoding: (try? fixture.bytes(fixture.input)) ?? Data(), as: UTF8.self)
            XCTAssertFalse(input.contains("RESIZE"), input)
        }
    }

    /// A legacy-input session whose display.fb holds a 200x100 frame.
    private func withFrame(_ body: (HvfEngineSession, URL) throws -> Void) throws {
        try withSession { session, root in
            let path = root.appendingPathComponent("display.fb")
            try Self.writeFrame(path, sequence: 2)
            try body(session, path)
        }
    }

    private static func writeFrame(_ path: URL, sequence: UInt64) throws {
        var frame = Data(count: 64 + 200 * 100 * 4)
        for (offset, value): (Int, UInt32) in [(0, 0x4256_4642), (4, 1), (8, 200), (12, 100), (16, 800)] {
            withUnsafeBytes(of: value.littleEndian) { frame.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        withUnsafeBytes(of: sequence.littleEndian) { frame.replaceSubrange(24..<32, with: $0) }
        try frame.write(to: path)
    }

    /// In an app window ⌘` cycles the Mac's windows, as in any Mac app; the VM window still sends it to Windows.
    func testCommandBacktickCyclesMacWindowsOnlyInAnAppWindow() throws {
        for crop in [nil, CGRect(x: 0, y: 0, width: 1, height: 1)] as [CGRect?] {
            let fixture = try HvfRuntimeKeyboardDraftFixture()
            defer { fixture.remove() }
            var frame = Data(count: 68)
            for (offset, value): (Int, UInt32) in [(0, 0x42564642), (8, 1), (12, 1), (16, 4), (24, 2)] {
                withUnsafeBytes(of: value.littleEndian) { frame.replaceSubrange(offset..<(offset + 4), with: $0) }
            }
            try frame.write(to: fixture.evidence.appendingPathComponent("display.fb"))
            try fixture.withSession { session in
                try fixture.connect(session)
                let view = FBLayerView(session: session, crop: crop)
                defer { view.teardown() }
                view.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
                let window = NSWindow(contentRect: view.frame, styleMask: [], backing: .buffered, defer: true)
                window.contentView = view
                defer { window.contentView = nil }
                XCTAssertTrue(window.makeFirstResponder(view))
                view.refreshFrame(at: 0)
                let backtick = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                    timestamp: 0, windowNumber: 0, context: nil, characters: "`", charactersIgnoringModifiers: "`",
                    isARepeat: false, keyCode: 50))
                XCTAssertEqual(view.performKeyEquivalent(with: backtick), crop == nil, "\(String(describing: crop))")
                let sent = try fixture.bytes(fixture.input).map { String(decoding: $0, as: UTF8.self) } ?? ""
                XCTAssertEqual(sent.contains("KEY"), crop == nil, sent)
            }
        }
    }
}
#endif
