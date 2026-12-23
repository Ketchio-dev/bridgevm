// viewer-build.sh /tmp/test-viewer --test — no presented window, guest, or real session files.
import AppKit

// Exercise the view's normal event and refresh paths without ordering a window or posting events.
private final class OffscreenWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { [.visible] }
}

@main
struct ViewerTests {
    @MainActor static func main() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        func publish(_ sequence: UInt64, width: UInt32, pixel: UInt32, replace: Bool = false) throws {
            let stride = width * 4 + 4
            var data = Data(count: 64 + Int(stride))
            data.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
                for (i, word) in [0x42564642, 1, width, 1, stride, 0x34325258].enumerated() {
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

        let ctl = file.appendingPathExtension("ctl")
        defer { try? FileManager.default.removeItem(at: ctl) }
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
        try publish(6, width: 2, pixel: 0)
        try checkPointerEvents(file, ctl)
        try FileManager.default.removeItem(at: file)
        precondition(display.next() == nil && !display.ready)

        var lines = [String]()
        let input = ViewerInput { lines.append($0) }
        func pointer(_ action: ViewerInput.Pointer, _ x: CGFloat, _ y: CGFloat, flags: NSEvent.ModifierFlags = []) {
            input.pointer(action, at: CGPoint(x: x, y: y), view: CGSize(width: 200, height: 200),
                          image: CGSize(width: 640, height: 320), flags: flags)
        }
        pointer(.press(right: false), 100, 180) // letterbox
        pointer(.move, 0, 150)
        pointer(.scroll(-0.5), 100, 100)
        pointer(.scroll(-0.5), 100, 100)
        pointer(.press(right: true), 100, 100)
        pointer(.release(right: true), 210, 20) // drag beyond the bottom right
        precondition(lines == ["POINTER move:0x0", "POINTER scroll:-1@16384x16384",
                               "POINTER right-press:16384x16384", "POINTER release:32767x32767"])
        lines.removeAll()
        input.modifiers([.control, .shift])
        input.key(0x08, down: true) // physical C with held modifiers
        input.key(0x2b, down: true) // comma must not split a command
        input.key(0x7b, down: true)
        pointer(.press(right: false), 100, 100, flags: [.control, .shift])
        input.releaseAll()
        input.releaseAll()
        precondition(lines == ["KEY down:ctrl", "KEY down:shift", "KEY text-hex:63", "KEY text-hex:2c",
                               "KEY down:left", "POINTER press:16384x16384", "POINTER release:16384x16384",
                               "KEY up:left", "KEY up:shift", "KEY up:ctrl"])
        print("Linux viewer: framebuffer, mapping and controls PASS")
    }

    @MainActor static func checkPointerEvents(_ file: URL, _ ctl: URL) throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let rect = NSRect(x: 0, y: 0, width: 200, height: 200)
        let window = OffscreenWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
        let viewer = Viewer(frame: rect)
        window.contentView = viewer
        viewer.attach(displayPath: file.path, control: ViewerControl(ctl.path)!)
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
        precondition(!window.isVisible && !NSApp.isActive)
    }
}
