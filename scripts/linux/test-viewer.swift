// viewer-build.sh /tmp/test-viewer --test — no presented window, guest, or real session files.
import AppKit

// Exercise the view's normal event and refresh paths without ordering a window or posting events.
private final class OffscreenWindow: NSWindow {
    var key = true
    var pointer = CGPoint(x: 50, y: 125)
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
    override var isKeyWindow: Bool { key }
    override var occlusionState: NSWindow.OcclusionState { [.visible] }
}

private final class OtherMouse: NSEvent {
    private let button: Int, flags: NSEvent.ModifierFlags, point: NSPoint
    init(_ button: Int = 2, flags: NSEvent.ModifierFlags = [], at point: NSPoint = NSPoint(x: 50, y: 125)) {
        self.button = button; self.flags = flags; self.point = point
        super.init()
    }
    required init?(coder: NSCoder) { nil }
    override var buttonNumber: Int { button }
    override var modifierFlags: NSEvent.ModifierFlags { flags }
    override var locationInWindow: NSPoint { point }
}

private final class TrackpadScroll: NSEvent {
    private let points: CGFloat, y: CGFloat
    private let gesture: NSEvent.Phase, flags: NSEvent.ModifierFlags
    init(_ points: CGFloat, _ phase: NSEvent.Phase = .changed, y: CGFloat = 125, flags: NSEvent.ModifierFlags = []) {
        self.points = points; self.y = y; gesture = phase; self.flags = flags
        super.init()
    }
    required init?(coder: NSCoder) { nil }
    override var locationInWindow: NSPoint { NSPoint(x: 50, y: y) }
    override var modifierFlags: NSEvent.ModifierFlags { flags }
    override var hasPreciseScrollingDeltas: Bool { true }
    override var scrollingDeltaY: CGFloat { points }
    override var phase: NSEvent.Phase { gesture }
    override var momentumPhase: NSEvent.Phase { gesture.isEmpty ? .began : [] }
}

@main
struct ViewerTests {
    @MainActor static func main() throws {
        let run = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: run) }
        let file = run.appendingPathComponent("display.fb")
        func publish(_ sequence: UInt64, width: UInt32, height: UInt32 = 1, pixel: UInt32, replace: Bool = false) throws {
            let stride = width * 4 + 4
            var data = Data(count: 64 + Int(stride * height))
            data.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
                for (i, word) in [0x42564642, 1, width, height, stride, 0x34325258].enumerated() {
                    p.storeBytes(of: word, toByteOffset: i * 4, as: UInt32.self)
                }
                p.storeBytes(of: sequence, toByteOffset: 24, as: UInt64.self)
                p.storeBytes(of: pixel, toByteOffset: 64, as: UInt32.self)
            }
            if replace { try data.write(to: file, options: .atomic) }
            else {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.write(contentsOf: data)
            }
        }
        let display = ViewerDisplay(file.path)
        try publish(2, width: 2, pixel: 0x00123456, replace: true)
        let first = display.next()!
        precondition(first.width == 2 && first.bytesPerRow == 12 && display.next() == nil)
        try publish(3, width: 2, pixel: 0)
        precondition(display.next() == nil) // odd sequence; the old CGImage owns its pixels
        let pixels = first.dataProvider!.data! as Data
        precondition(pixels.prefix(4) == Data([0x56, 0x34, 0x12, 0]))
        try publish(3, width: 4, pixel: 0)
        precondition(display.next() == nil && display.ready) // in-progress resize keeps the old image
        try publish(4, width: 4, pixel: 0)
        precondition(display.next()?.width == 4) // same inode, larger mapping
        try publish(4, width: 1, pixel: 0, replace: true)
        precondition(display.next()?.width == 1) // new inode with the same sequence

        let ctl = run.appendingPathComponent("input.ctl")
        try Data("KEY enter\n".utf8).write(to: ctl)
        let control = ViewerControl(ctl.path)!
        try control.append("KEY down:ctrl")
        let before = try String(contentsOf: ctl, encoding: .utf8)
        precondition(before == "KEY enter\nKEY down:ctrl\n")
        let consumer = try FileHandle(forWritingTo: ctl)
        try consumer.truncate(atOffset: 0)
        try consumer.close()
        try control.append("KEY up:ctrl")
        let after = try String(contentsOf: ctl, encoding: .utf8)
        precondition(after == "KEY up:ctrl\n")
        try Data().write(to: ctl, options: .atomic)
        precondition((try? control.append("KEY tab")) == nil) // never follow a replacement
        try publish(6, width: 400, height: 200, pixel: 0)
        try checkViewer(file, ctl)
        precondition(display.next() == nil && !display.ready)

        var lines = [String]()
        let input = ViewerInput { lines.append($0) }
        func pointer(_ action: ViewerInput.Pointer, _ x: CGFloat, _ y: CGFloat, flags: NSEvent.ModifierFlags = []) {
            input.pointer(action, at: CGPoint(x: x, y: y), view: CGSize(width: 200, height: 200),
                          image: CGSize(width: 640, height: 320), flags: flags)
        }
        pointer(.press(.left), 100, 180) // letterbox
        pointer(.move, 0, 150)
        pointer(.scroll(-0.5), 100, 100)
        pointer(.scroll(-0.5), 100, 100)
        pointer(.press(.right), 100, 100)
        pointer(.press(.middle), 50, 125)
        pointer(.release(.middle), 50, 125)
        pointer(.drag, 150, 100)
        pointer(.release(.right), 210, 20) // drag beyond the bottom right
        precondition(lines == ["POINTER move:0x0", "POINTER scroll:-1@16384x16384",
                               "POINTER right-press:16384x16384", "POINTER move:24575x16384", "POINTER release:32767x32767"])
        lines.removeAll()
        input.modifiers([.control, .shift])
        input.key(0x08, down: true) // physical C with held modifiers
        input.key(0x2b, down: true) // comma must not split a command
        input.key(0x7b, down: true)
        pointer(.press(.left), 100, 100, flags: [.control, .shift])
        input.releaseAll()
        input.releaseAll()
        precondition(lines == ["KEY down:ctrl", "KEY down:shift", "KEY text-hex:63", "KEY text-hex:2c",
                               "KEY down:left", "POINTER press:16384x16384", "POINTER release:16384x16384",
                               "KEY up:left", "KEY up:shift", "KEY up:ctrl"])
        print("Linux viewer: framebuffer, mapping, controls, physical keys, three buttons, focus and guest cursor PASS")
    }

    @MainActor static func checkViewer(_ file: URL, _ ctl: URL) throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let rect = NSRect(x: 0, y: 0, width: 200, height: 200)
        let window = OffscreenWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
        let viewer = Viewer(frame: rect)
        var shown: [NSCursor] = []
        viewer.guestCursor.setCursor = { shown.append($0) }
        viewer.guestCursor.currentCursor = { shown.last ?? .arrow }
        var now: TimeInterval = 1
        viewer.guestCursor.uptime = { now }
        window.contentView = viewer
        viewer.attach(displayPath: file.path, control: ViewerControl(ctl.path)!)
        precondition(window.makeFirstResponder(viewer))
        viewer.refresh()
        func mouse(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: 50, y: 125), modifierFlags: flags,
                               timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        viewer.mouseDown(with: mouse(.leftMouseDown, .command))
        viewer.mouseDragged(with: mouse(.leftMouseDragged, .command))
        viewer.mouseUp(with: mouse(.leftMouseUp, .command))
        // Shift was already held on entry. Command interrupts the drag even without flagsChanged.
        viewer.mouseDown(with: mouse(.leftMouseDown, .shift))
        viewer.mouseDragged(with: mouse(.leftMouseDragged, [.shift, .command]))
        viewer.mouseUp(with: mouse(.leftMouseUp, .command))
        let lines = try String(contentsOf: ctl, encoding: .utf8)
        precondition(lines == "KEY down:shift\nPOINTER press:8192x8192\nPOINTER release:8192x8192\nKEY up:shift\n",
                     "unexpected guest input: \(lines)")
        // Two short swipes are separate, but momentum belongs to the same swipe.
        viewer.scrollWheel(with: TrackpadScroll(24, .began))
        viewer.scrollWheel(with: TrackpadScroll(0, .ended))
        viewer.scrollWheel(with: TrackpadScroll(0, .began, y: 10)) // Start in the letterbox, then move onto the guest.
        viewer.scrollWheel(with: TrackpadScroll(16)) // Not a notch in this gesture.
        viewer.scrollWheel(with: TrackpadScroll(-32)) // A full notch, even after reversing.
        viewer.scrollWheel(with: TrackpadScroll(-16))
        viewer.scrollWheel(with: TrackpadScroll(0, .ended))
        viewer.scrollWheel(with: TrackpadScroll(-16, [], y: 100)) // Momentum completes the last notch.
        viewer.scrollWheel(with: TrackpadScroll(32, .began, flags: .command))
        let afterScroll = try String(contentsOf: ctl, encoding: .utf8)
        precondition(afterScroll == lines + "POINTER scroll:-1@8192x8192\nPOINTER scroll:-1@8192x16384\n",
                     "trackpad: \(afterScroll)")

        // Of AppKit's extra buttons, only middle reaches Linux. A second button cannot steal a drag.
        viewer.otherMouseDown(with: OtherMouse(3))
        viewer.otherMouseUp(with: OtherMouse(3))
        viewer.otherMouseDown(with: OtherMouse(flags: .command))
        viewer.otherMouseUp(with: OtherMouse(flags: .command))
        viewer.otherMouseDown(with: OtherMouse())
        viewer.mouseDown(with: mouse(.leftMouseDown))
        viewer.mouseDragged(with: mouse(.leftMouseDragged))
        viewer.mouseUp(with: mouse(.leftMouseUp))
        viewer.otherMouseDragged(with: OtherMouse(at: NSPoint(x: 100, y: 100)))
        viewer.otherMouseUp(with: OtherMouse(at: NSPoint(x: 220, y: 0)))
        // Command and blur each release once, even if the matching up arrives later.
        viewer.otherMouseDown(with: OtherMouse())
        viewer.otherMouseDragged(with: OtherMouse(flags: .command))
        viewer.otherMouseDragged(with: OtherMouse()) // Command released before mouse-up.
        viewer.otherMouseUp(with: OtherMouse(at: .zero))
        viewer.otherMouseDown(with: OtherMouse())
        precondition(window.makeFirstResponder(nil))
        viewer.otherMouseUp(with: OtherMouse(at: .zero))
        precondition(window.makeFirstResponder(viewer))
        let afterMiddle = try String(contentsOf: ctl, encoding: .utf8)
        let press = "POINTER middle-press:8192x8192\n"
        let release = "POINTER release:8192x8192\n"
        let drag = press + "POINTER move:8192x8192\nPOINTER move:16384x16384\nPOINTER release:32767x32767\n"
        precondition(afterMiddle == afterScroll + drag + press + release + press + release, "middle: \(afterMiddle)")

        // A sidecar can arrive and change without a framebuffer publish. Keep its inode
        // and write BVCR as the device does, including straight-alpha BGRA and hot spot.
        let cursor = file.deletingLastPathComponent().appendingPathComponent("display.cursor")
        func publishCursor(_ sequence: UInt32, flags: UInt32, hotX: UInt32 = 2) throws {
            var data = Data(count: 64 + 64 * 64 * 4)
            data.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
                let words: [UInt32] = [0x42564352, 1, 64, 64, 256, 0x34325241, sequence, 0,
                                       sequence / 2, flags, 100, 50, 0, 0, hotX, 4, 0xff123456]
                for (i, word) in words.enumerated() { p.storeBytes(of: word, toByteOffset: i * 4, as: UInt32.self) }
            }
            let handle = try FileHandle(forWritingTo: cursor)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            viewer.refresh()
        }
        precondition(shown.isEmpty)
        try Data().write(to: cursor)
        now += 1
        try publishCursor(2, flags: 1) // No shape this boot.
        precondition(shown.isEmpty)
        try publishCursor(4, flags: 3)
        precondition(shown.count == 1 && shown.last?.image.size == CGSize(width: 32, height: 32))
        precondition(shown.last?.hotSpot == CGPoint(x: 1, y: 2))
        try publishCursor(6, flags: 2) // Hidden.
        precondition(shown.last === NSCursor.arrow)
        try publishCursor(8, flags: 3, hotX: 6)
        precondition(shown.last?.hotSpot == CGPoint(x: 3, y: 2))
        window.pointer.y = 10 // Black bar.
        viewer.refresh()
        precondition(shown.last === NSCursor.arrow)
        window.pointer.y = 125
        viewer.refresh()
        precondition(shown.last !== NSCursor.arrow)

        // ISO swaps the two positions around the ANSI grave key. Use synthetic
        // per-event hardware types, not the Mac's active input source or key labels.
        func physical(_ code: UInt16, type: Int64, down: Bool, flags: CGEventFlags = []) {
            let cg = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
            cg.setIntegerValueField(.keyboardEventKeyboardType, value: type)
            cg.flags = flags
            let event = NSEvent(cgEvent: cg)!
            if down { viewer.keyDown(with: event) } else { viewer.keyUp(with: event) }
        }
        // Return and keypad Enter overlap: releasing one must not lift the other.
        physical(0x24, type: 40, down: true)
        physical(0x4c, type: 40, down: true, flags: .maskNumericPad)
        physical(0x24, type: 40, down: false)
        physical(0x4c, type: 40, down: false, flags: .maskNumericPad)
        let afterEnter = try String(contentsOf: ctl, encoding: .utf8)
        precondition(afterEnter == afterMiddle + "KEY down:enter\nKEY down:keypadenter\nKEY up:enter\nKEY up:keypadenter\n",
                     "Return + keypad Enter: \(afterEnter.dropFirst(afterMiddle.count))")
        let rightOption = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
        physical(0x2b, type: 40, down: true, flags: .maskAlternate) // generic Option stays left Alt
        physical(0x32, type: 41, down: true, flags: [.maskShift, rightOption])
        physical(0x32, type: 41, down: false, flags: [.maskShift, rightOption])
        physical(0x0a, type: 41, down: true)
        physical(0x0a, type: 41, down: false)
        physical(0x0a, type: 40, down: true) // Not an ISO event: no guessed mapping.
        physical(0x32, type: 40, down: true, flags: .maskShift)
        physical(0x2c, type: 40, down: true, flags: .maskShift)
        physical(0x32, type: 41, down: true, flags: [.maskShift, rightOption])
        precondition(window.makeFirstResponder(nil))
        let afterKeys = try String(contentsOf: ctl, encoding: .utf8)
        precondition(afterKeys == afterEnter + "KEY down:alt\nKEY text-hex:2c\nKEY up:alt\n" +
                     "KEY down:rightalt\nKEY down:shift\nKEY down:isobackslash\n" +
                     "KEY up:isobackslash\nKEY up:rightalt\nKEY up:shift\nKEY down:isograve\nKEY up:isograve\n" +
                     "KEY down:shift\nKEY text-hex:60\nKEY text-hex:2f\nKEY down:rightalt\nKEY down:isobackslash\n" +
                     "KEY up:isobackslash\nKEY up:rightalt\nKEY up:shift\n", "physical keys: \(afterKeys)")
        precondition(window.makeFirstResponder(viewer))
        now += 1
        viewer.refresh()
        // Send real AppKit key events to the offscreen responder; no event posting or capture.
        let left = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                    windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                    isARepeat: false, keyCode: 0x7b)!
        // A Command shortcut can reach any of these paths without flagsChanged.
        // No later Left-up or blur should be needed to end the guest hold.
        func commandC(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .command, timestamp: 0,
                             windowNumber: 0, context: nil, characters: "c", charactersIgnoringModifiers: "c",
                             isARepeat: false, keyCode: 0x08)!
        }
        let shortcut = commandC(.keyDown)
        var expected = afterKeys
        func interrupt(_ action: () -> Void) throws {
            viewer.keyDown(with: left)
            action()
            expected += "KEY down:left\nKEY up:left\n"
            let actual = try String(contentsOf: ctl, encoding: .utf8)
            precondition(actual == expected, "Command: \(actual.dropFirst(afterKeys.count))")
        }
        try interrupt { precondition(!viewer.performKeyEquivalent(with: shortcut)) }
        viewer.keyDown(with: shortcut) // Fallthrough must not release twice or send C.
        try interrupt { viewer.keyDown(with: shortcut) }
        try interrupt { viewer.keyUp(with: commandC(.keyUp)) }
        window.firstResponder?.keyDown(with: left)
        precondition(window.makeFirstResponder(nil))
        viewer.keyDown(with: left) // A late event after losing focus must not re-press the key.
        let afterFocus = try String(contentsOf: ctl, encoding: .utf8)
        precondition(afterFocus == expected + "KEY down:left\nKEY up:left\n", "focus: \(afterFocus)")
        precondition(shown.last === NSCursor.arrow)
        viewer.mouseDown(with: mouse(.leftMouseDown))
        viewer.mouseUp(with: mouse(.leftMouseUp))
        precondition(window.firstResponder === viewer)
        now += 1
        viewer.refresh()
        precondition(shown.last !== NSCursor.arrow)
        window.key = false
        viewer.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        viewer.refresh()
        precondition(shown.last === NSCursor.arrow)
        window.key = true
        now += 1
        viewer.refresh()
        precondition(shown.last !== NSCursor.arrow)
        try FileManager.default.removeItem(at: cursor)
        viewer.refresh()
        precondition(shown.last === NSCursor.arrow)
        try Data().write(to: cursor)
        now += 1
        try publishCursor(8, flags: 3)
        precondition(shown.last?.hotSpot == CGPoint(x: 1, y: 2)) // Replaced inode, same sequence.
        window.contentView = nil
        precondition(shown.last === NSCursor.arrow && viewer.guestCursor.state == nil)
        window.contentView = viewer
        precondition(window.makeFirstResponder(viewer))
        now += 1
        viewer.refresh()
        precondition(shown.last !== NSCursor.arrow)
        try FileManager.default.removeItem(at: file) // The cursor sidecar still exists.
        viewer.refresh()
        precondition(shown.last === NSCursor.arrow && viewer.guestCursor.state == nil)
        precondition(!window.isVisible && !NSApp.isActive)
    }
}
