#if canImport(AppKit)
import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// Shift+click, Ctrl+click, Ctrl+scroll and the middle button through the real display view: an agent that
/// advertised MODIFIERS gets the held modifiers on each button and scroll request, and one that advertised
/// MIDDLE gets the middle button. Without the markers nothing changes: modifiers dropped, middle left to the Mac.
@MainActor
final class HvfPointerModifierInputTests: XCTestCase {
    /// A synthetic AppKit button or scroll event; the view reads only these fields.
    private final class PointerEvent: NSEvent {
        private let flags: NSEvent.ModifierFlags, button: Int, location: NSPoint
        private let wheel: CGFloat, precise: Bool, momentum: Bool, clicks: Int, moved: CGVector
        private let pinch: CGFloat, step: NSEvent.Phase
        init(_ flags: NSEvent.ModifierFlags = [], button: Int = 0, at location: NSPoint = NSPoint(x: 160, y: 100),
             wheel: CGFloat = 1, precise: Bool = false, momentum: Bool = false, clicks: Int = 1,
             moved: CGVector = .zero, pinch: CGFloat = 0, phase: NSEvent.Phase = []) {
            self.flags = flags; self.button = button; self.location = location; self.wheel = wheel
            self.precise = precise; self.momentum = momentum; self.clicks = clicks; self.moved = moved
            self.pinch = pinch; self.step = phase
            super.init()
        }
        required init?(coder: NSCoder) { nil }
        override var modifierFlags: NSEvent.ModifierFlags { flags }
        override var buttonNumber: Int { button }
        override var locationInWindow: NSPoint { location }
        override var deltaX: CGFloat { moved.dx }
        override var deltaY: CGFloat { moved.dy }
        override var scrollingDeltaX: CGFloat { 0 }
        override var scrollingDeltaY: CGFloat { wheel }
        override var hasPreciseScrollingDeltas: Bool { precise }
        override var phase: NSEvent.Phase { step }
        override var magnification: CGFloat { pinch }
        override var momentumPhase: NSEvent.Phase { momentum ? .changed : [] }
        override var clickCount: Int { clicks }
    }

    /// agent.ctl lines up to the end of negotiation; `deliver` acknowledges everything after them.
    private var negotiated = 0

    /// A drag past the display's edge (onto the title bar, off the window) ends on that edge, as a real screen's edge
    /// stops the cursor there: Windows snaps a dragged window only when the pointer reaches the edge.
    func testADragPastTheDisplayEdgeEndsOnTheEdge() throws {
        try withOrderedDisplay(pointer: []) { view, session, fixture in
            view.mouseDown(with: PointerEvent())
            view.mouseDragged(with: PointerEvent(at: NSPoint(x: 160, y: 197)))
            view.refreshFrame(at: 1)
            view.mouseDragged(with: PointerEvent(at: NSPoint(x: 160, y: 230)))
            view.refreshFrame(at: 2)
            view.mouseUp(with: PointerEvent(at: NSPoint(x: 400, y: 230)))
            let sent = try deliver(fixture, session)
            XCTAssertEqual(sent.last, "release:32767x0", "\(sent)")
            XCTAssertTrue(sent.contains("move:16384x0"), "\(sent)")
        }
    }

    func testRightButtonHeldAcrossPauseIsReleasedOnlyOnce() throws {
        let store = try HvfRuntimeSessionStoreFixture(); defer { store.clean() }
        enum Return { case mouseUp, focusLoss, failedSuspend }
        for path in [Return.mouseUp, .focusLoss, .failedSuspend] {
            try withOrderedDisplay(pointer: []) { view, session, fixture in
                session.config.virtioGpu2d = true
                view.rightMouseDown(with: PointerEvent(button: 1))
                XCTAssertEqual(try deliver(fixture, session), ["rightpress:16384x16384"])
                negotiated = try fixture.commands().count
                if path == .failedSuspend {
                    session.config.libraryContext = .init(config: store.config(), rootURL: store.root)
                    XCTAssertEqual(session.requestSuspend(), .requested)
                    session.suspendReported("BVSUSPEND failed: busy")
                } else {
                    XCTAssertEqual(session.requestPause(), .requested)
                    session.pauseReported("BVPAUSE paused")
                    XCTAssertEqual(session.requestResume(), .requested)
                    session.pauseReported("BVPAUSE resumed")
                }
                XCTAssertEqual(try deliver(fixture, session), ["rightrelease:16384x16384"])
                negotiated = try fixture.commands().count
                if path == .focusLoss { view.windowResignedKey() }
                view.rightMouseUp(with: PointerEvent(button: 1))
                view.rightMouseDown(with: PointerEvent(button: 1))
                view.rightMouseUp(with: PointerEvent(button: 1))
                XCTAssertEqual(try deliver(fixture, session), ["rightpress:16384x16384", "rightrelease:16384x16384"], "\(path)")
                let control = path == .failedSuspend ? "SUSPEND\n" : "PAUSE\nRESUME\n"
                XCTAssertEqual(try fixture.bytes(fixture.input), Data(control.utf8))
            }
        }
    }

    func testPauseReleasesOnlyTheOrderedButtonDuringHardwareFallback() throws {
        try withOrderedDisplay(pointer: []) { view, session, fixture in
            var now = session.hostNow()
            session.hostNow = { now }
            view.rightMouseDown(with: PointerEvent(button: 1))
            XCTAssertEqual(try deliver(fixture, session), ["rightpress:16384x16384"])
            negotiated = try fixture.commands().count
            XCTAssertTrue(session.sendToolbarKey("ctrl+alt+delete")) // simulated input.ctl only
            XCTAssertTrue(session.inputDriver.router.fallback)
            view.mouseDown(with: PointerEvent())
            XCTAssertEqual(session.requestPause(), .requested)
            session.pauseReported("BVPAUSE paused")
            XCTAssertEqual(session.requestResume(), .requested)
            session.pauseReported("BVPAUSE resumed")
            XCTAssertEqual(try deliver(fixture, session), ["rightrelease:16384x16384"])
            negotiated = try fixture.commands().count
            view.mouseUp(with: PointerEvent())
            try fixture.probeTakes(); session.poll(); now += 2; session.poll()
            XCTAssertFalse(session.inputDriver.router.fallback)
            view.rightMouseUp(with: PointerEvent(button: 1))
            XCTAssertEqual(try deliver(fixture, session), [])
            let hid = try XCTUnwrap(try fixture.bytes(fixture.input))
            XCTAssertEqual(String(decoding: hid, as: UTF8.self),
                "KEY ctrl+alt+delete\nPOINTER press:16384x16384\nPAUSE\nRESUME\nPOINTER release:16384x16384\n")
        }
    }

    func testPauseDoesNotForgetAHardwareButtonRelease() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture(); defer { fixture.remove() }
        try withDisplay(fixture) { view, session in
            try fixture.connect(session)
            session.beginOwnedInputBoot()
            view.mouseDown(with: PointerEvent())
            XCTAssertEqual(session.requestPause(), .requested)
            view.windowResignedKey()
            view.mouseUp(with: PointerEvent())
            let lines = try XCTUnwrap(try fixture.bytes(fixture.input))
            XCTAssertEqual(String(decoding: lines, as: UTF8.self), "POINTER press:16384x16384\nPAUSE\nPOINTER release:16384x16384\n")
        }
    }

    /// A left release must never inject WM_RBUTTONUP: Windows opens a context menu even without a right down.
    func testButtonReleasesStaySeparateDuringAChord() throws {
        try withOrderedDisplay(pointer: ["MIDDLE"]) { view, session, fixture in
            view.mouseDown(with: PointerEvent())
            view.rightMouseDown(with: PointerEvent(button: 1))
            view.mouseUp(with: PointerEvent())
            view.otherMouseDown(with: PointerEvent(button: 2))
            view.rightMouseUp(with: PointerEvent(button: 1))
            view.otherMouseUp(with: PointerEvent(button: 2))
            XCTAssertEqual(try deliver(fixture, session), ["press:16384x16384", "rightpress:16384x16384",
                "release:16384x16384", "middlepress:16384x16384", "rightrelease:16384x16384", "middlerelease:16384x16384"])
        }
    }

    /// A press refused for room (a full queue behind a request in flight) sends no release at its mouse-up: Windows
    /// would get it alone, and a lone right up opens a context menu. A click after the queue drains goes through whole.
    func testAPressRefusedForRoomSendsNoRelease() throws {
        try withOrderedDisplay(pointer: ["MIDDLE"]) { view, session, fixture in
            for _ in 0..<HvfOrderedInputQueue.maximumEvents { XCTAssertTrue(session.sendDisplayInput(.key("enter"))) }
            view.rightMouseDown(with: PointerEvent(button: 1))
            view.rightMouseUp(with: PointerEvent(button: 1))
            view.mouseDown(with: PointerEvent())
            view.mouseUp(with: PointerEvent())
            view.otherMouseDown(with: PointerEvent(button: 2))
            view.otherMouseUp(with: PointerEvent(button: 2))
            XCTAssertEqual(try deliver(fixture, session),
                           Array(repeating: "KEYINPUT enter", count: HvfOrderedInputQueue.maximumEvents))
            negotiated = try fixture.commands().count
            view.rightMouseDown(with: PointerEvent(button: 1))
            view.rightMouseUp(with: PointerEvent(button: 1))
            XCTAssertEqual(try deliver(fixture, session), ["rightpress:16384x16384", "rightrelease:16384x16384"])
        }
    }

    /// Shift+click extends a selection only when the press and release carry Shift.
    func testAShiftClickReachesTheGuestWithShiftHeldOnItsPressAndRelease() throws {
        try withOrderedDisplay(pointer: ["MODIFIERS"]) { view, session, fixture in
            view.mouseDown(with: PointerEvent(.shift))
            view.mouseUp(with: PointerEvent(.shift))
            view.mouseDown(with: PointerEvent())
            view.mouseUp(with: PointerEvent())
            XCTAssertEqual(try deliver(fixture, session), ["press:16384x16384:s", "release:16384x16384:s",
                                                           "press:16384x16384", "release:16384x16384"])
        }
    }

    func testCommandClickIsCtrlClickOnTheMacStyleAndAPlainClickWithTheWindowsKeyStyle() throws {
        try withOrderedDisplay(pointer: ["MODIFIERS"]) { view, session, fixture in
            view.mouseDown(with: PointerEvent([.command, .option, .capsLock]))
            view.mouseUp(with: PointerEvent([.control, .shift, .function]))
            view.rightMouseDown(with: PointerEvent(.command))
            view.rightMouseUp(with: PointerEvent())
            session.config.commandKeyMode = .windows
            view.mouseDown(with: PointerEvent([.command, .shift]))
            view.mouseUp(with: PointerEvent(.capsLock))
            XCTAssertEqual(try deliver(fixture, session), ["press:16384x16384:ca", "release:16384x16384:cs",
                                                           "rightpress:16384x16384:c", "rightrelease:16384x16384",
                                                           "press:16384x16384:s", "release:16384x16384"])
        }
    }

    /// A drag's press and release carry what is held at each; its moves carry nothing, so the guest gets no
    /// modifier key per frame.
    func testADragCarriesModifiersOnItsPressAndReleaseOnly() throws {
        try withOrderedDisplay(pointer: ["MODIFIERS"]) { view, session, fixture in
            view.mouseDown(with: PointerEvent(.option))
            view.mouseDragged(with: PointerEvent(.option, at: NSPoint(x: 80, y: 50)))
            view.refreshFrame(at: 1)
            view.mouseUp(with: PointerEvent(.option))
            let sent = try deliver(fixture, session)
            XCTAssertEqual(sent.count, 3, "\(sent)")
            XCTAssertEqual(sent.first, "press:16384x16384:a")
            XCTAssertEqual(sent.dropFirst().first?.hasPrefix("move:"), true, "\(sent)")
            XCTAssertEqual(sent.dropFirst().first?.contains(":a"), false, "\(sent)")
            XCTAssertEqual(sent.last, "release:16384x16384:a")
        }
    }

    func testHalfAScrollDoesNotTurnIntoZoomWhenCommandGoesDown() throws {
        try withOrderedDisplay(pointer: ["MODIFIERS"]) { view, session, fixture in
            // 320 points show one guest pixel, so 24,000 points are one notch and these are half of one.
            view.scrollWheel(with: PointerEvent(wheel: 12_000, precise: true))
            view.scrollWheel(with: PointerEvent(.command, wheel: 12_000, precise: true))
            XCTAssertEqual(try deliver(fixture, session), [], "A plain scroll must not count toward Ctrl+wheel")
            view.scrollWheel(with: PointerEvent(.command, wheel: 12_000, precise: true))
            XCTAssertEqual(try deliver(fixture, session), ["scroll:1@16384x16384:c"])
        }
    }

    /// A flick, then ⌘C while the page still coasts: the coasting must not become Ctrl+wheel and zoom the page.
    func testCommandPressedWhileAScrollCoastsDoesNotZoom() throws {
        try withOrderedDisplay(pointer: ["SCROLL_UNITS", "MODIFIERS"]) { view, session, fixture in
            view.scrollWheel(with: PointerEvent(wheel: 24_000, precise: true))
            view.scrollWheel(with: PointerEvent(.command, wheel: 24_000, precise: true, momentum: true))
            XCTAssertEqual(try deliver(fixture, session).filter { $0.hasSuffix(":c") }, [])
            view.scrollWheel(with: PointerEvent(.command, wheel: 24_000, precise: true))
            XCTAssertEqual(try deliver(fixture, session).last?.hasSuffix(":c"), true, "a new scroll with Command does zoom")
        }
    }

    func testCtrlScrollCarriesCtrlAsUnitsOrNotches() throws {
        try withOrderedDisplay(pointer: ["SCROLL_UNITS", "MODIFIERS"]) { view, session, fixture in
            view.scrollWheel(with: PointerEvent(.command))
            XCTAssertEqual(try deliver(fixture, session), ["scrollunits:120,0@16384x16384:c"])
        }
        try withOrderedDisplay(pointer: ["MODIFIERS"]) { view, session, fixture in
            view.scrollWheel(with: PointerEvent(.shift))
            XCTAssertEqual(try deliver(fixture, session), ["scroll:1@16384x16384:s"])
        }
    }

    /// A pinch is Ctrl+wheel, a whole notch per 10%. What is left over counts within its gesture only.
    func testAPinchZoomsWithCtrlAndTheWheel() throws {
        for (pointer, notch, out) in [(["SCROLL_UNITS", "MODIFIERS"], "scrollunits:120,0", "scrollunits:-360,0"),
                                      (["MODIFIERS"], "scroll:1", "scroll:-3")] {
            try withOrderedDisplay(pointer: pointer) { view, session, fixture in
                view.magnify(with: PointerEvent(pinch: 0.06, phase: .began))
                XCTAssertEqual(try deliver(fixture, session), [], "less than a notch")
                view.magnify(with: PointerEvent(pinch: 0.06, phase: .changed))
                XCTAssertEqual(try deliver(fixture, session), [notch + "@16384x16384:c"])
                negotiated = try fixture.commands().count
                view.magnify(with: PointerEvent(pinch: 0.09, phase: .changed))
                XCTAssertEqual(try deliver(fixture, session), [notch + "@16384x16384:c"], "0.02 was left over")
                negotiated = try fixture.commands().count
                view.magnify(with: PointerEvent(pinch: 0.09, phase: .began))
                XCTAssertEqual(try deliver(fixture, session), [], "a new gesture starts from nothing")
                view.magnify(with: PointerEvent(pinch: -0.35, phase: .began))
                XCTAssertEqual(try deliver(fixture, session), [out + "@16384x16384:c"])
            }
        }
    }

    func testPinchAndSwipeReachTheSecondDisplayAndAppWindows() throws {
        try withOrderedDisplay(pointer: ["SCROLL_UNITS", "MODIFIERS", "XBUTTONS"]) { main, session, fixture in
            session.config.virtioGpu2d = true
            session.config.secondDisplay = true
            for (view, place) in [(FBLayerView(session: session, display: .second), "2/16384x16384"),
                                  (FBLayerView(session: session, crop: CGRect(x: 0, y: 0, width: 160, height: 100)), "8192x8192")] {
                defer { view.teardown() }
                view.frame = main.frame
                view.show(NSImage(size: main.frame.size), guestSize: main.frame.size)
                negotiated = try fixture.commands().count
                view.magnify(with: PointerEvent(pinch: 0.1, phase: .began))
                view.swipe(with: PointerEvent(moved: .init(dx: 1, dy: 0)))
                XCTAssertEqual(try deliver(fixture, session), ["scrollunits:120,0@\(place):c",
                                                               "backpress:\(place)", "backrelease:\(place)"])
            }
        }
    }

    /// Without its Ctrl a pinch would scroll the page, so then nothing goes.
    func testAPinchSendsNothingWhereItCannotZoom() throws {
        let pinch = PointerEvent(pinch: 0.5, phase: .began)
        try withOrderedDisplay(pointer: ["SCROLL_UNITS"]) { view, session, fixture in
            view.magnify(with: pinch)
            XCTAssertEqual(try deliver(fixture, session), [], "no MODIFIERS marker")
        }
        try withOrderedDisplay(pointer: Self.capturing) { view, session, fixture in
            capture(view, session)
            view.magnify(with: pinch)
            XCTAssertEqual(try deliver(fixture, session), [], "captured mouse")
        }
        try withOrderedDisplay(pointer: ["SCROLL_UNITS", "MODIFIERS"]) { view, session, fixture in
            session.config.virtioGpu2d = true
            view.magnify(with: PointerEvent(pinch: 0.09, phase: .began))
            XCTAssertEqual(session.requestPause(), .requested)
            view.magnify(with: PointerEvent(pinch: 0.5, phase: .changed))
            session.pauseReported("BVPAUSE paused")
            XCTAssertEqual(session.requestResume(), .requested)
            session.pauseReported("BVPAUSE resumed")
            view.magnify(with: PointerEvent(pinch: 0.05, phase: .changed))
            XCTAssertEqual(try deliver(fixture, session), [], "paused")
        }
        for linux in [false, true] { // the VMM's HID mouse
            let fixture = try HvfRuntimeKeyboardDraftFixture()
            defer { fixture.remove() }
            try withDisplay(fixture) { view, session in
                session.config.linuxGuest = linux
                try fixture.connect(session)
                view.magnify(with: pinch)
                XCTAssertNil(try fixture.bytes(fixture.input), "linux: \(linux)")
            }
        }
    }

    /// macOS calls a press a few points from the last one a double-click; Windows wants it within 2 pixels.
    func testTheSecondPressOfADoubleClickLandsOnTheFirst() throws {
        try withOrderedDisplay(pointer: []) { view, session, fixture in
            let drifted = NSPoint(x: 163, y: 98)
            view.mouseDown(with: PointerEvent())
            view.mouseUp(with: PointerEvent())
            view.mouseDown(with: PointerEvent(at: drifted, clicks: 2))
            view.mouseUp(with: PointerEvent(at: drifted, clicks: 2))
            view.mouseDown(with: PointerEvent(at: drifted))
            let presses = try deliver(fixture, session).filter { $0.hasPrefix("press:") }
            XCTAssertEqual(presses.count, 3, "\(presses)")
            XCTAssertEqual(presses.prefix(2), ["press:16384x16384", "press:16384x16384"])
            XCTAssertNotEqual(presses.last, "press:16384x16384", "a new click goes where it is")
        }
    }

    func testAMiddleClickAndDragReachOnlyAnAgentThatTakesTheMiddleButton() throws {
        try withOrderedDisplay(pointer: ["MIDDLE"]) { view, session, fixture in
            view.otherMouseDown(with: PointerEvent(.command, button: 2))
            view.otherMouseDragged(with: PointerEvent(button: 2, at: NSPoint(x: 80, y: 50)))
            view.refreshFrame(at: 1)
            view.otherMouseUp(with: PointerEvent(button: 2))
            view.otherMouseDown(with: PointerEvent(button: 3))
            view.otherMouseUp(with: PointerEvent(button: 3))
            let sent = try deliver(fixture, session)
            XCTAssertEqual(sent.count, 3, "\(sent)")
            XCTAssertEqual(sent.first, "middlepress:16384x16384", "no MODIFIERS marker: Command is dropped")
            XCTAssertEqual(sent.dropFirst().first?.hasPrefix("move:"), true, "\(sent)")
            XCTAssertEqual(sent.last, "middlerelease:16384x16384", "button 3 stays with the Mac")
        }
        try withOrderedDisplay(pointer: ["MIDDLE", "MODIFIERS"]) { view, session, fixture in
            view.otherMouseDown(with: PointerEvent(.command, button: 2))
            view.otherMouseUp(with: PointerEvent(.command, button: 2))
            XCTAssertEqual(try deliver(fixture, session), ["middlepress:16384x16384:c", "middlerelease:16384x16384:c"])
        }
    }

    func testPageSwipesSendOneBackOrForwardClickAndLeaveAHeldButtonAlone() throws {
        let back = PointerEvent(moved: .init(dx: 1, dy: 0))
        let forward = PointerEvent(moved: .init(dx: -1, dy: 0))
        try withOrderedDisplay(pointer: ["XBUTTONS"]) { view, session, fixture in
            view.swipe(with: back)
            view.swipe(with: forward)
            view.swipe(with: PointerEvent(moved: .init(dx: 0, dy: 1)))
            XCTAssertEqual(try deliver(fixture, session), ["backpress:16384x16384", "backrelease:16384x16384",
                                                           "forwardpress:16384x16384", "forwardrelease:16384x16384"])
            negotiated = try fixture.commands().count
            view.otherMouseDown(with: PointerEvent(button: 3))
            view.swipe(with: back)
            XCTAssertEqual(try deliver(fixture, session), ["backpress:16384x16384"])
            negotiated = try fixture.commands().count
            view.otherMouseUp(with: PointerEvent(button: 3))
            XCTAssertEqual(try deliver(fixture, session), ["backrelease:16384x16384"])
        }
        try withOrderedDisplay(pointer: []) { view, session, fixture in
            view.swipe(with: back)
            XCTAssertEqual(try deliver(fixture, session), [])
            XCTAssertNil(try fixture.bytes(fixture.input))
        }
        try withOrderedDisplay(pointer: Self.capturing + ["XBUTTONS"]) { view, session, fixture in
            capture(view, session)
            view.swipe(with: back)
            XCTAssertEqual(try deliver(fixture, session), [])
        }
    }

    /// A mouse's back (3) and forward (4) buttons reach only an agent that advertised XBUTTONS. A release goes out
    /// only for a press that did: alone, it would make a browser go back.
    func testTheBackAndForwardButtonsReachOnlyAnAgentThatTakesThem() throws {
        try withOrderedDisplay(pointer: ["XBUTTONS"]) { view, session, fixture in
            view.otherMouseDown(with: PointerEvent(button: 3))
            view.otherMouseUp(with: PointerEvent(button: 3))
            view.otherMouseDown(with: PointerEvent(button: 4))
            view.otherMouseUp(with: PointerEvent(button: 4))
            view.otherMouseUp(with: PointerEvent(button: 3))
            view.otherMouseDown(with: PointerEvent(button: 5))
            view.otherMouseUp(with: PointerEvent(button: 5))
            XCTAssertEqual(try deliver(fixture, session), ["backpress:16384x16384", "backrelease:16384x16384",
                                                           "forwardpress:16384x16384", "forwardrelease:16384x16384"])
        }
        try withOrderedDisplay(pointer: ["MIDDLE", "MODIFIERS"]) { view, session, fixture in
            view.otherMouseDown(with: PointerEvent(button: 3))
            view.otherMouseUp(with: PointerEvent(button: 3))
            view.otherMouseDown(with: PointerEvent(button: 2))
            view.otherMouseUp(with: PointerEvent(button: 2))
            XCTAssertEqual(try deliver(fixture, session), ["middlepress:16384x16384", "middlerelease:16384x16384"],
                           "no XBUTTONS marker: back stays with the Mac")
        }
    }

    /// No Back press reached Windows. Neither a physical up nor a later focus loss should navigate
    /// when the ordered route comes back, even if the user held the button through recovery.
    func testUninsertedBackPressCannotLeaveAReleaseArmedAfterFallback() throws {
        for heldThroughRecovery in [false, true] {
            try withOrderedDisplay(pointer: ["XBUTTONS"]) { view, session, fixture in
                let now = session.hostNow()
                session.hostNow = { now }
                view.otherMouseDown(with: PointerEvent(button: 3))
                let press = try XCTUnwrap(try fixture.commands().last)
                let id = try XCTUnwrap(press.split(separator: " ").dropFirst().first)
                try fixture.appendLog("BVAGENT CMD POINTERINPUT \(id) exit=1\n"
                    + "BVINPUT_FAILED \(id) unicode-input-incomplete inserted=0 requested=1\n"
                    + "BVAGENT END POINTERINPUT \(id)\n")
                session.poll()
                XCTAssertTrue(session.inputDriver.router.fallback)
                if !heldThroughRecovery { view.otherMouseUp(with: PointerEvent(button: 3)) }
                XCTAssertNil(try fixture.bytes(fixture.input))
                negotiated = try fixture.commands().count
                session.hostNow = { now.addingTimeInterval(2) }
                session.poll()
                XCTAssertTrue(session.guestXButtons)
                if heldThroughRecovery { view.otherMouseUp(with: PointerEvent(button: 3)) }
                view.windowResignedKey()
                XCTAssertEqual(try deliver(fixture, session), [], "held through recovery: \(heldThroughRecovery)")

                // A fresh press after recovery must still be released on focus loss.
                view.otherMouseDown(with: PointerEvent(button: 3))
                view.windowResignedKey()
                XCTAssertEqual(try deliver(fixture, session), ["backpress:16384x16384", "backrelease:16384x16384"])
            }
        }
    }

    private static let capturing = ["RELATIVE", "SCROLL_UNITS", "MODIFIERS", "MIDDLE"]

    /// Records where the Mac pointer is held (true) and let go (false) instead of touching the real one.
    private func capture(_ view: FBLayerView, _ session: HvfEngineSession, _ held: @escaping (Bool) -> Void = { _ in }) {
        view.windowIsKey = { true }
        view.holdMacPointer = { held($0 != nil) }
        view.captureMouse()
        XCTAssertTrue(session.mouseCaptured)
    }

    func testACapturedMouseSendsEveryCountAndClicksWithoutAPosition() throws {
        try withOrderedDisplay(pointer: Self.capturing) { view, session, fixture in
            capture(view, session)
            // The first move is in flight, the later ones wait and are summed, fractions included.
            for step in 1...40 {
                view.mouseMoved(with: PointerEvent(moved: CGVector(dx: 2.5, dy: -1)))
                view.refreshFrame(at: Double(step))
                session.poll()
            }
            view.mouseDown(with: PointerEvent(.shift))
            view.mouseDragged(with: PointerEvent(moved: CGVector(dx: 7, dy: 0)))
            view.mouseUp(with: PointerEvent())
            view.scrollWheel(with: PointerEvent())
            let sent = try deliver(fixture, session)
            let moves = sent.filter { $0.hasPrefix("moveby:") }.map { $0.dropFirst(7).split(separator: ",").map { Int($0)! } }
            XCTAssertEqual(moves.map { $0[0] }.reduce(0, +), 107, "\(sent)")
            XCTAssertEqual(moves.map { $0[1] }.reduce(0, +), -40, "\(sent)")
            XCTAssertEqual(Array(sent.suffix(4)), ["press:here:s", "moveby:7,0", "release:here", "scrollunits:120,0@here"])
        }
    }

    /// W, D, Shift and Space held with a move and a click. The Mac's Korean input source gives other characters for the
    /// same places, a repeat sends nothing, and every way out leaves nothing down.
    func testACapturedKeyboardHoldsPhysicalKeysAndReleasesThem() throws {
        func key(_ type: NSEvent.EventType, _ code: UInt16, _ characters: String, repeat again: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: again, keyCode: code))
        }
        for focusLoss in [false, true] {
            try withOrderedDisplay(pointer: Self.capturing, keys: ["HOLD", "PHYSICAL"]) { view, session, fixture in
                capture(view, session)
                view.keyDown(with: try key(.keyDown, 0x0d, "ㅈ"))
                view.keyDown(with: try key(.keyDown, 0x0d, "ㅈ", repeat: true))
                view.flagsChanged(with: try modifier(0x38, flags: .shift))
                view.mouseMoved(with: PointerEvent(moved: CGVector(dx: 9, dy: 0)))
                view.keyDown(with: try key(.keyDown, 0x02, "D"))
                view.mouseDown(with: PointerEvent(.shift))
                view.keyDown(with: try key(.keyDown, 0x31, " "))
                XCTAssertEqual(try deliver(fixture, session), ["KEYINPUT down:w", "KEYINPUT down:shift", "moveby:9,0",
                    "KEYINPUT down:d", "press:here", "KEYINPUT down:space"])
                negotiated = try fixture.commands().count
                if focusLoss {
                    view.windowResignedKey()
                } else {
                    view.keyUp(with: try key(.keyUp, 0x0d, "ㅈ"))
                    view.flagsChanged(with: try modifier(0x38, flags: []))
                    view.mouseUp(with: PointerEvent())
                    view.keyUp(with: try key(.keyUp, 0x31, " "))
                    view.keyUp(with: try key(.keyUp, 0x02, "ㅇ"))
                }
                XCTAssertEqual(Set(try deliver(fixture, session)), ["KEYINPUT up:w", "KEYINPUT up:shift", "release:here",
                                                                    "KEYINPUT up:space", "KEYINPUT up:d"])
                XCTAssertTrue(session.heldKeys.actions.isEmpty)
                XCTAssertNil(try fixture.bytes(fixture.input))
            }
        }
    }

    func testCapturedShiftStaysDownUntilBothShiftKeysAreUp() throws {
        try withOrderedDisplay(pointer: Self.capturing, keys: ["HOLD", "PHYSICAL"]) { view, session, fixture in
            capture(view, session)
            view.flagsChanged(with: try modifier(0x38, flags: .shift))
            view.flagsChanged(with: try modifier(0x3c, flags: .shift))
            view.flagsChanged(with: try modifier(0x38, flags: .shift)) // only the right Shift remains
            XCTAssertEqual(try deliver(fixture, session), ["KEYINPUT down:shift"])
            negotiated = try fixture.commands().count
            view.flagsChanged(with: try modifier(0x3c, flags: []))
            XCTAssertEqual(try deliver(fixture, session), ["KEYINPUT up:shift"])
            XCTAssertTrue(session.heldKeys.actions.isEmpty)
        }
    }

    /// Captured from the menu mid-syllable, the text goes first: the keyboard holds keys from then on.
    func testCapturingWhileComposingSendsTheSyllable() throws {
        try withOrderedDisplay(pointer: Self.capturing, keys: ["HOLD", "PHYSICAL"]) { view, session, fixture in
            view.setMarkedText("한", selectedRange: NSRange(location: 1, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            capture(view, session)
            XCTAssertFalse(view.hasMarkedText())
            XCTAssertEqual(try deliver(fixture, session), ["TEXTINPUT 한"])
        }
    }

    /// Movement made while the queue has no room is kept, not lost.
    func testCapturedMovementWaitsForRoom() throws {
        try withOrderedDisplay(pointer: Self.capturing) { view, session, fixture in
            capture(view, session)
            for _ in 0..<HvfOrderedInputQueue.maximumEvents { XCTAssertTrue(session.sendDisplayInput(.key("enter"))) }
            view.mouseMoved(with: PointerEvent(moved: CGVector(dx: 5, dy: 0)))
            view.refreshFrame(at: 1)
            view.mouseMoved(with: PointerEvent(moved: CGVector(dx: 6, dy: 0)))
            XCTAssertFalse(try deliver(fixture, session).contains { $0.hasPrefix("moveby:") })
            negotiated = try fixture.commands().count
            view.refreshFrame(at: 2)
            XCTAssertEqual(try deliver(fixture, session), ["moveby:11,0"])
        }
    }

    func testTheShortcutFocusLossPauseStopAndCloseReleaseACapturedMouse() throws {
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .command],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "m",
            isARepeat: false, keyCode: 0x2e))
        let ways: [(String, (FBLayerView, HvfEngineSession) -> Void)] = [
            ("shortcut", { view, _ in XCTAssertTrue(view.performKeyEquivalent(with: shortcut)) }),
            ("focus", { view, _ in view.windowResignedKey() }),
            ("pause", { view, session in session.pause = .paused; view.refreshFrame(at: 1) }),
            ("stop", { view, session in session.connectionState = .stopping; view.refreshFrame(at: 1) }),
            ("close", { view, _ in view.window?.contentView = nil })]
        for (name, end) in ways {
            try withOrderedDisplay(pointer: Self.capturing) { view, session, fixture in
                var held: [Bool] = []
                capture(view, session) { held.append($0) }
                view.mouseDown(with: PointerEvent())
                view.mouseMoved(with: PointerEvent(moved: CGVector(dx: 3, dy: 0)))
                view.refreshFrame(at: 0)
                if name != "stop", name != "close" { _ = try deliver(fixture, session); negotiated = try fixture.commands().count }
                end(view, session)
                XCTAssertFalse(session.mouseCaptured, name)
                XCTAssertEqual(held, [true, false], name)
                if name == "shortcut" || name == "focus" { XCTAssertEqual(try deliver(fixture, session), ["release:here"], name) }
            }
        }
    }

    /// SwiftUI aborts on a session change while it takes the view down (FBLayerView.teardown).
    func testASwiftUITeardownWhileCapturedChangesTheSessionOneTurnLater() throws {
        try withOrderedDisplay(pointer: Self.capturing, keys: ["HOLD", "PHYSICAL"]) { view, session, fixture in
            var pointerHeld: [Bool] = []
            capture(view, session) { pointerHeld.append($0) }
            session.holdPhysicalKey("w", keyCode: 0x0d)
            view.mouseDown(with: PointerEvent())
            XCTAssertEqual(try deliver(fixture, session), ["KEYINPUT down:w", "press:here"])
            negotiated = try fixture.commands().count
            try fixture.appendLog("BVAGENT SERVICE alive t=9\n") // the next poll publishes it
            var changes = 0
            let observation = session.objectWillChange.sink { changes += 1 }
            view.teardown(whileSwiftUITearsDown: true)
            XCTAssertEqual(changes, 0)
            XCTAssertEqual(pointerHeld, [true, false], "the Mac has its pointer back at once")
            XCTAssertEqual(try fixture.commands().count, negotiated, "nothing polled the session")
            observation.cancel()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertFalse(session.mouseCaptured)
            XCTAssertEqual(Set(try deliver(fixture, session)), ["KEYINPUT up:w", "release:here"])
        }
    }

    func testSecondDisplayFrameLossDoesNotReleaseTheFirstDisplaysCapturedKeys() throws {
        try withOrderedDisplay(pointer: Self.capturing, keys: ["HOLD", "PHYSICAL"]) { view, session, fixture in
            session.config.virtioGpu2d = true
            session.config.secondDisplay = true
            let second = FBLayerView(session: session, display: .second)
            second.windowIsKey = { false }
            second.holdMacPointer = { _ in XCTFail("the other display never captured the pointer") }
            defer { second.teardown() }
            second.show(NSImage(size: view.frame.size), guestSize: view.frame.size)
            var held: [Bool] = []
            capture(view, session) { held.append($0) }
            view.flagsChanged(with: try modifier(0x3b, flags: .control))
            second.invalidateDisplay()
            XCTAssertTrue(session.mouseCaptured)
            XCTAssertEqual(try deliver(fixture, session), ["KEYINPUT down:ctrl"])
            negotiated = try fixture.commands().count
            view.releaseMouse()
            XCTAssertEqual(held, [true, false])
            XCTAssertEqual(try deliver(fixture, session), ["KEYINPUT up:ctrl"])
        }
    }

    func testPrimaryFrameLossAndLateTeardownLeaveSecondaryCaptureAlone() throws {
        try withOrderedDisplay(pointer: Self.capturing, keys: ["HOLD", "PHYSICAL"]) { first, session, fixture in
            session.config.virtioGpu2d = true
            session.config.secondDisplay = true
            first.windowIsKey = { false }
            first.holdMacPointer = { _ in XCTFail("primary never captured") }
            let second = FBLayerView(session: session, display: .second)
            let window = NSWindow(contentRect: first.frame, styleMask: [], backing: .buffered, defer: true)
            window.contentView = second
            second.stopDisplayLink()
            defer { second.teardown(); window.contentView = nil }
            second.show(NSImage(size: first.frame.size), guestSize: first.frame.size)
            capture(second, session)
            second.flagsChanged(with: try modifier(0x38, flags: .shift))
            second.mouseDown(with: PointerEvent())
            XCTAssertEqual(try deliver(fixture, session), ["KEYINPUT down:shift", "press:here"])
            negotiated = try fixture.commands().count
            first.invalidateDisplay()
            XCTAssertEqual(session.heldKeys.action(0x38), "shift")
            first.teardown(whileSwiftUITearsDown: true)
            first.window?.contentView = nil
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertTrue(session.mouseCaptured)
            XCTAssertEqual(try deliver(fixture, session), [])
            negotiated = try fixture.commands().count
            second.releaseMouse()
            XCTAssertEqual(try deliver(fixture, session), ["release:here", "KEYINPUT up:shift"])
        }
    }

    func testReleaseShortcutFindsTheOwnerWhileItsReplacementIsAttached() throws {
        try withOrderedDisplay(pointer: Self.capturing) { first, session, _ in
            let other = FBLayerView(session: session)
            let window = NSWindow(contentRect: first.frame, styleMask: [], backing: .buffered, defer: true)
            window.contentView = other
            other.stopDisplayLink()
            defer { other.teardown(); window.contentView = nil }
            other.show(NSImage(size: first.frame.size), guestSize: first.frame.size)
            // Either view can come first in the frame source's unordered set.
            let owner = session.frameSource.vmView === first ? other : first
            let replacement = owner === first ? other : first
            replacement.holdMacPointer = { _ in XCTFail("replacement did not capture") }
            var held: [Bool] = []
            capture(owner, session) { held.append($0) }
            XCTAssertTrue(session.captureView === owner)
            let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .control],
                timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "m",
                isARepeat: false, keyCode: 0x2e))
            XCTAssertTrue(replacement.performKeyEquivalent(with: shortcut))
            XCTAssertEqual(held, [true, false])
            XCTAssertFalse(session.mouseCaptured)
        }
    }

    func testReleaseFromTheOtherDisplayAndReplacingACapturedView() throws {
        try withOrderedDisplay(pointer: Self.capturing, keys: ["HOLD", "PHYSICAL"]) { first, session, _ in
            session.config.virtioGpu2d = true
            session.config.secondDisplay = true
            first.holdMacPointer = { _ in XCTFail("the first window never captured") }
            let window = NSWindow(contentRect: first.frame, styleMask: [], backing: .buffered, defer: true)
            let second = FBLayerView(session: session, display: .second)
            window.contentView = second
            second.stopDisplayLink()
            second.show(NSImage(size: first.frame.size), guestSize: first.frame.size)
            var held: [Bool] = []
            capture(second, session) { held.append($0) }
            second.windowIsKey = { false }
            first.windowIsKey = { true }
            XCTAssertTrue(session.captureView === second, "the menu still releases the owner")
            let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .control],
                timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "m",
                isARepeat: false, keyCode: 0x2e))
            XCTAssertTrue(first.performKeyEquivalent(with: shortcut))
            XCTAssertEqual(held, [true, false])
            XCTAssertFalse(session.mouseCaptured)

            capture(second, session) { held.append($0) }
            second.windowResignedKey()
            XCTAssertFalse(session.mouseCaptured)
            capture(second, session) { held.append($0) }
            session.connectionState = .stopping
            second.hostPointer = { nil }
            second.guestCursor.setCursor = { _ in }
            second.guestCursor.hideUntilMouseMoves = {}
            second.refreshFrame(at: 1)
            XCTAssertFalse(session.mouseCaptured)
            XCTAssertEqual(held, [true, false, true, false, true, false])
            session.connectionState = .connected(host: "draft-fixture")
            second.show(NSImage(size: first.frame.size), guestSize: first.frame.size)
            held = []
            capture(second, session) { held.append($0) }
            second.teardown(whileSwiftUITearsDown: true)
            let replacement = FBLayerView(session: session, display: .second)
            replacement.holdMacPointer = { _ in XCTFail("a new view never captured") }
            window.contentView = replacement
            replacement.stopDisplayLink()
            defer { replacement.teardown(); window.contentView = nil }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(held, [true, false])
            XCTAssertFalse(session.mouseCaptured)
        }
    }

    func testCaptureNoticeFollowsTheOwnerNotTheKeyWindow() throws {
        // SwiftUI renders a change on the next turn, and lets a hosting view's session go after its pool drains.
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        try withOrderedDisplay(pointer: Self.capturing) { first, session, fixture in
            defer { settle() }
            try autoreleasepool {
                session.config.virtioGpu2d = true
                session.config.secondDisplay = true
                let display = session.secondDisplay
                try HvfFramebufferAvailabilityFixture.writeFrame(fixture.evidence.appendingPathComponent("display2.fb"))
                display.poll()
                let window = try XCTUnwrap(display.windowToShow { view in
                    let window = NSWindow(contentRect: first.frame, styleMask: [], backing: .buffered, defer: true)
                    window.isReleasedWhenClosed = false
                    window.contentView = view
                    return window
                })
                defer { display.close() }
                let second = try XCTUnwrap(window.contentView as? FBLayerView)
                second.stopDisplayLink()
                second.show(NSImage(size: first.frame.size), guestSize: first.frame.size)
                let primary = NSHostingView(rootView: HvfMouseCaptureNotice(session: session))
                capture(first, session)
                settle()
                @MainActor func shownNotice() -> NSView? { second.subviews.first { $0 is NSHostingView<HvfMouseCaptureText> } }
                XCTAssertGreaterThan(primary.fittingSize.height, 0)
                XCTAssertNil(shownNotice())
                first.releaseMouse()
                var held: [Bool] = []
                capture(second, session) { held.append($0) }
                second.windowIsKey = { false }
                XCTAssertTrue(session.captureView === second)
                settle()
                XCTAssertTrue(session.mouseCaptured)
                XCTAssertEqual(primary.fittingSize.height, 0, "the other display has the pointer")
                let notice = try XCTUnwrap(shownNotice())
                second.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(notice.frame.height, 0)
                XCTAssertEqual(notice.frame.minY, 0)
                XCTAssertLessThanOrEqual(notice.frame.width, second.bounds.width)
                XCTAssertEqual(window.frame.size, first.frame.size, "the notice never resizes the window")
                XCTAssertTrue(second.hitTest(CGPoint(x: notice.frame.midX, y: notice.frame.midY)) === second)
                XCTAssertTrue(window.firstResponder === second)
                second.releaseMouse()
                XCTAssertNil(shownNotice())
                second.windowIsKey = { true }
                capture(second, session) { held.append($0) }
                XCTAssertNotNil(shownNotice())
                display.close()
                XCTAssertEqual(held, [true, false, true, false])
                XCTAssertNil(shownNotice())
                XCTAssertFalse(session.mouseCaptured)
            }
        }
    }

    /// Capture Mouse from the menu while the second display's window is key.
    func testTheMenuCapturesInTheDisplayWithTheKeyWindow() throws {
        try withOrderedDisplay(pointer: Self.capturing) { view, session, _ in
            session.config.virtioGpu2d = true
            session.config.secondDisplay = true
            let second = FBLayerView(session: session, display: .second)
            defer { second.teardown() }
            let window = NSWindow(contentRect: view.frame, styleMask: [], backing: .buffered, defer: true)
            window.contentView = second
            defer { window.contentView = nil }
            view.windowIsKey = { false }
            second.windowIsKey = { true }
            XCTAssertTrue(session.captureView === second)
            view.windowIsKey = { true }
            second.windowIsKey = { false }
            XCTAssertTrue(session.captureView === view)
        }
    }

    func testCaptureNeedsAnAgentThatTakesRelativeMoves() throws {
        try withOrderedDisplay(pointer: ["SCROLL_UNITS"]) { view, session, _ in
            view.windowIsKey = { true }
            view.holdMacPointer = { _ in XCTFail("the Mac pointer was held") }
            view.captureMouse()
            XCTAssertFalse(session.mouseCaptured)
            XCTAssertEqual(session.mouseCaptureUnavailable, "needs current Guest Tools")
        }
    }

    /// A press Windows took is still released after movement, and nothing a captured mouse did goes to the VMM's mouse.
    func testCapturedInputInRecovery() {
        var held = HvfPointerHeldState()
        held.sent(.pointer("press:here:s"))
        held.sent(.pointer("moveby:4,5"))
        XCTAssertEqual(held.releases, [.pointer("release:here")])
        for command in ["moveby:4,5", "press:here", "release:here", "scrollunits:120,0@here"] {
            XCTAssertNotNil(HvfPointerInputEncoding.eventCount(command), command)
            XCTAssertNil(HvfEngineSession.legacyPointerLine(command), command)
        }
        for command in ["moveby:0,0", "moveby:32768,0", "moveby:1", "move:here", "moveby:here"] {
            XCTAssertNil(HvfPointerInputEncoding.eventCount(command), command)
        }
    }

    func testNewHelperDoesNotReceiveThePreviousBootsRightMouseUp() throws {
        try withOrderedDisplay(pointer: []) { view, session, fixture in
            view.rightMouseDown(with: PointerEvent(button: 1))
            XCTAssertEqual(try deliver(fixture, session), ["rightpress:16384x16384"])
            try fixture.appendLog(HvfGuestResetRecord.processRecreation + "\n" + HvfEngineSessionGuestResetGateTests.boot)
            session.poll(); session.poll()
            let query = try XCTUnwrap(try fixture.commands().last)
            XCTAssertTrue(query.hasPrefix("INPUTCAPS "))
            let id = try XCTUnwrap(query.split(separator: " ").dropFirst().first)
            try fixture.appendLog("BVAGENT CMD \(query) exit=0\nBVINPUT_CAPS \(id) 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\nBVAGENT END \(query)\n")
            session.poll(); session.poll()
            negotiated = try fixture.commands().count
            view.rightMouseUp(with: PointerEvent(button: 1))
            XCTAssertEqual(try deliver(fixture, session), [])
            XCTAssertNil(try fixture.bytes(fixture.input))
        }
    }

    func testUnwritableHIDPressDoesNotArmAReleaseAfterTheFileRecovers() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try withDisplay(fixture) { view, session in
            try fixture.connect(session)
            session.beginOwnedInputBoot()
            try FileManager.default.createDirectory(at: fixture.input, withIntermediateDirectories: false)
            view.rightMouseDown(with: PointerEvent(button: 1))
            try FileManager.default.removeItem(at: fixture.input)
            view.rightMouseUp(with: PointerEvent(button: 1))
            XCTAssertNil(try fixture.bytes(fixture.input))
            view.rightMouseDown(with: PointerEvent(button: 1))
            view.rightMouseUp(with: PointerEvent(button: 1))
            XCTAssertEqual(try fixture.bytes(fixture.input), Data("POINTER right-press:16384x16384\nPOINTER release:16384x16384\n".utf8))
            try fixture.probeTakes(); session.poll()
            let query = try XCTUnwrap(try fixture.commands().last)
            let id = try XCTUnwrap(query.split(separator: " ").dropFirst().first)
            try fixture.appendLog("BVAGENT CMD \(query) exit=0\nBVINPUT_CAPS \(id) 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\nBVAGENT END \(query)\n")
            let later = session.hostNow().addingTimeInterval(2)
            session.hostNow = { later }
            session.poll(); session.poll()
            XCTAssertTrue(session.inputDriver.router.activated, "the failed press cannot have an outstanding receipt")
        }
    }

    /// An agent without the markers, and the VMM's HID path, get exactly what they got before.
    func testWithoutTheMarkersModifiersAreDroppedAndTheMiddleButtonStaysWithTheMac() throws {
        try withOrderedDisplay(pointer: ["SCROLL_UNITS"]) { view, session, fixture in
            view.mouseDown(with: PointerEvent(.shift))
            view.mouseUp(with: PointerEvent(.shift))
            view.otherMouseDown(with: PointerEvent(button: 2))
            view.otherMouseUp(with: PointerEvent(button: 2))
            view.scrollWheel(with: PointerEvent(.command))
            XCTAssertEqual(try deliver(fixture, session), ["press:16384x16384", "release:16384x16384",
                                                           "scrollunits:120,0@16384x16384"])
        }
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try withDisplay(fixture) { view, session in
            try fixture.connect(session)
            view.mouseDown(with: PointerEvent(.shift))
            view.mouseUp(with: PointerEvent(.shift))
            view.otherMouseDown(with: PointerEvent(button: 2))
            view.otherMouseUp(with: PointerEvent(button: 2))
            let input = try XCTUnwrap(try fixture.bytes(fixture.input))
            XCTAssertEqual(String(decoding: input, as: UTF8.self), "POINTER press:16384x16384\nPOINTER release:16384x16384\n")
        }
    }

    /// A Command held for a click is a modifier, not a bare tap: releasing it must not also open Start.
    func testAModifiedClickStillCancelsABareCommandTap() throws {
        try withOrderedDisplay(pointer: ["MODIFIERS"]) { view, session, fixture in
            view.flagsChanged(with: try modifier(0x37, flags: .command))
            view.mouseDown(with: PointerEvent(.command))
            view.mouseUp(with: PointerEvent(.command))
            view.flagsChanged(with: try modifier(0x37, flags: []))
            view.flagsChanged(with: try modifier(0x37, flags: .command))
            view.flagsChanged(with: try modifier(0x37, flags: []))
            XCTAssertEqual(try deliver(fixture, session), ["press:16384x16384:c", "release:16384x16384:c", "KEYINPUT win"])
        }
    }

    private func modifier(_ code: UInt16, flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
            keyCode: code))
    }

    /// Acknowledges each ordered command as the agent would and returns pointer payloads, other input as `VERB value`.
    private func deliver(_ fixture: HvfRuntimeKeyboardDraftFixture, _ session: HvfEngineSession) throws -> [String] {
        var sent: [String] = []
        var seen = negotiated
        while true {
            session.poll()
            session.poll()
            let commands = try fixture.commands()
            guard commands.count > seen else { return sent }
            for command in commands[seen...] {
                let words = command.split(separator: " ").map(String.init)
                guard words.count == 3, let data = Data(base64Encoded: words[2]) else { XCTFail(command); return sent }
                let value = String(decoding: data, as: UTF8.self)
                let event: HvfOrderedInputQueue.Event = words[0] == "KEYINPUT" ? .key(value)
                    : words[0] == "TEXTINPUT" ? .text(value) : .pointer(value)
                let count = try XCTUnwrap(HvfGuestInputEncoding(event)?.insertedEventCount, command)
                sent.append(words[0] == "POINTERINPUT" ? value : words[0] + " " + value)
                let label = words[0] + " " + words[1]
                try fixture.appendLog("BVAGENT CMD \(label) exit=0\nBVINPUT_INSERTED \(words[1]) \(count)\nBVAGENT END \(label)\n")
            }
            seen = commands.count
        }
    }

    private func withOrderedDisplay(
        pointer: [String], keys: [String] = [], _ body: (FBLayerView, HvfEngineSession, HvfRuntimeKeyboardDraftFixture) throws -> Void
    ) throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try withDisplay(fixture) { view, session in
            try fixture.negotiateOrderedInput(session, modifierChords: true, pointer: pointer, keys: keys)
            negotiated = try fixture.commands().count
            try body(view, session, fixture)
        }
    }

    /// A one-pixel guest display in a window, the view first responder.
    private func withDisplay(_ fixture: HvfRuntimeKeyboardDraftFixture,
                             _ body: (FBLayerView, HvfEngineSession) throws -> Void) throws {
        var frame = Data(count: 68)
        for (offset, value): (Int, UInt32) in [(0, 0x42564642), (8, 1), (12, 1), (16, 4), (24, 2)] {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { frame.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        try frame.write(to: fixture.evidence.appendingPathComponent("display.fb"))
        try fixture.withSession { session in
            let view = FBLayerView(session: session)
            defer { view.teardown() }
            view.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
            let window = NSWindow(contentRect: view.frame, styleMask: [], backing: .buffered, defer: true)
            window.contentView = view
            defer { window.contentView = nil }
            XCTAssertTrue(window.makeFirstResponder(view))
            view.refreshFrame(at: 0)
            XCTAssertTrue(view.guestInputAvailable)
            try body(view, session)
        }
    }
}
#endif
