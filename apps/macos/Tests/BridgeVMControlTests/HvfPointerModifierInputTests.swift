#if canImport(AppKit)
import AppKit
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
        private let wheel: CGFloat, precise: Bool, momentum: Bool, clicks: Int
        init(_ flags: NSEvent.ModifierFlags = [], button: Int = 0, at location: NSPoint = NSPoint(x: 160, y: 100),
             wheel: CGFloat = 1, precise: Bool = false, momentum: Bool = false, clicks: Int = 1) {
            self.flags = flags; self.button = button; self.location = location; self.wheel = wheel
            self.precise = precise; self.momentum = momentum; self.clicks = clicks
            super.init()
        }
        required init?(coder: NSCoder) { nil }
        override var modifierFlags: NSEvent.ModifierFlags { flags }
        override var buttonNumber: Int { button }
        override var locationInWindow: NSPoint { location }
        override var scrollingDeltaX: CGFloat { 0 }
        override var scrollingDeltaY: CGFloat { wheel }
        override var hasPreciseScrollingDeltas: Bool { precise }
        override var phase: NSEvent.Phase { [] }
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
                let event: HvfOrderedInputQueue.Event = words[0] == "KEYINPUT" ? .key(value) : .pointer(value)
                let count = try XCTUnwrap(HvfGuestInputEncoding(event)?.insertedEventCount, command)
                sent.append(words[0] == "POINTERINPUT" ? value : words[0] + " " + value)
                let label = words[0] + " " + words[1]
                try fixture.appendLog("BVAGENT CMD \(label) exit=0\nBVINPUT_INSERTED \(words[1]) \(count)\nBVAGENT END \(label)\n")
            }
            seen = commands.count
        }
    }

    private func withOrderedDisplay(
        pointer: [String], _ body: (FBLayerView, HvfEngineSession, HvfRuntimeKeyboardDraftFixture) throws -> Void
    ) throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try withDisplay(fixture) { view, session in
            try fixture.negotiateOrderedInput(session, modifierChords: true, pointer: pointer)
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
