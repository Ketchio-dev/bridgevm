// Build with viewer-build.sh; run: viewer <display.fb> <input.ctl>
// Trusted HVF session files only. input.ctl holds keystrokes in plain text; do not type secrets.
// ANSI and ISO positions, Shift/Control/Option, left/right/middle drag and vertical wheel. Command stays on the Mac.
// The window fits the current guest mode; resizing it does not request a guest mode change.
import AppKit
import Carbon.HIToolbox

final class ViewerDisplay {
    private let path: String
    let cursorPath: String
    private var mapping: HvfFramebufferMapping?
    // A growing mapping may still be mid-write. Keep the last image and held inputs until it settles.
    var ready: Bool { mapping != nil }
    private var shown = UInt64.max
    private var reader = HvfFramebufferFrameReader()

    init(_ path: String) {
        self.path = path
        cursorPath = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("cursor").path
        reader.pause = { _, _ in } // Never spin on the UI thread; another tick will come.
    }

    // The HVF writer grows but never truncates a live mapping. Check identity and size before
    // every access, including after a mode change or a new writer replacing the file.
    func next() -> CGImage? {
        if mapping == nil || mapping?.currentLength(matching: path) != mapping?.length {
            mapping = HvfFramebufferMapping(path: path)
            shown = .max
        }
        guard let mapping,
              HvfFramebufferFrameReader.readUInt32(mapping.pointer, at: 20) == 0x34325258 else { return nil }
        var copy = HvfFramebufferImageCopy()
        guard case let .frame(width, height, sequence, _) = reader.read(
            mapping.pointer, length: mapping.length, shown: shown, into: &copy),
              let buffer = copy.buffer,
              let image = HvfFramebufferImageFactory().make(buffer: buffer, byteCount: copy.byteCount,
                  width: width, height: height, stride: copy.stride) else { return nil }
        shown = sequence
        return image
    }
}

// Pin the provided file (never create it). The probe can truncate consumed lines while
// holding this same lock, so O_APPEND alone could lose a key release during compaction.
final class ViewerControl {
    private let file: FileHandle
    private let path: String

    init?(_ path: String) {
        let fd = open(path, O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        self.path = path
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              HvfFramebufferFileIdentity.length(fd, matching: path) != nil else { return nil }
    }

    func append(_ line: String) throws {
        let fd = file.fileDescriptor
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { flock(fd, LOCK_UN) }
        guard HvfFramebufferFileIdentity.length(fd, matching: path) != nil else { throw CocoaError(.fileNoSuchFile) }
        try file.write(contentsOf: Data((line + "\n").utf8))
    }
}

// Only the probe's live_input KEY and POINTER grammar. The xHCI keyboard ORs held modifiers
// into every tap; plain character keys cannot be held, so send one ASCII tap per Mac repeat.
final class ViewerInput {
    private let send: (String) -> Void
    private var held: [String] = []
    private var heldButton: Button?
    private var position = "0x0"
    private var wheel: CGFloat = 0

    init(send: @escaping (String) -> Void) { self.send = send }

    private func hold(_ name: String, down: Bool) {
        guard held.contains(name) != down else { return }
        if down { held.append(name) } else { held.removeAll { $0 == name } }
        send("KEY \(down ? "down" : "up"):\(name)")
    }

    func modifiers(_ flags: NSEvent.ModifierFlags) {
        hold("ctrl", down: flags.contains(.control))
        // NX_DEVICELALTKEYMASK / NX_DEVICERALTKEYMASK. Preserve left Alt
        // when an event has only the generic Option bit; Linux decides AltGr.
        let right = flags.contains(.option) && flags.rawValue & 0x40 != 0
        hold("alt", down: flags.contains(.option) && (!right || flags.rawValue & 0x20 != 0))
        hold("rightalt", down: right)
        hold("shift", down: flags.contains(.shift))
    }

    func key(_ event: NSEvent, down: Bool) {
        if event.modifierFlags.contains(.command) { releaseAll(); return }
        if down { modifiers(event.modifierFlags) }
        let code = event.keyCode
        // Apple's ISO USB mapping swaps the keys below Escape and beside
        // left Shift. Use this event's keyboard, never the selected language.
        if code == 0x0a || code == 0x32,
           let type = event.cgEvent?.getIntegerValueField(.keyboardEventKeyboardType),
           let id = Int16(exactly: type), KBGetLayoutType(id) == kKeyboardISO {
            hold(code == 0x0a ? "isograve" : "isobackslash", down: down)
        } else {
            key(code, down: down)
        }
    }

    func key(_ code: UInt16, down: Bool) {
        // Linux distinguishes KEY_KPENTER from KEY_ENTER; the shared chord map merges them.
        if code == kVK_ANSI_KeypadEnter { hold("keypadenter", down: down); return }
        guard let name = HvfModifierChord.keyName(keyCode: code, charactersIgnoringModifiers: "", shift: false)
        else { return }
        if HvfModifierChord.named.contains(name) || name == HvfModifierChord.printScreen {
            hold(name, down: down)
        } else if down {
            let key = HvfModifierChord.punctuation.first { $0.value == name }?.key ?? name
            if key.utf8.count == 1, let byte = key.utf8.first {
                send("KEY text-hex:\(String(byte, radix: 16))")
            }
        }
    }

    enum Button: String { case left = "press", right = "right-press", middle = "middle-press" }
    enum Pointer { case move, press(Button), drag, release(Button), scroll(CGFloat, beginsGesture: Bool = false) }

    func pointer(_ action: Pointer, at point: CGPoint, view: CGSize, image: CGSize,
                 flags: NSEvent.ModifierFlags) {
        // Command-click belongs to the Mac. An interrupted guest drag still needs its release,
        // even if the modifier transition was delivered to another responder.
        if flags.contains(.command) { releaseAll(); return }
        // A press replaces the HID button bitmap. Ignore a second press and its release,
        // but keep following the pointer whichever button AppKit names on a drag.
        switch action {
        case .press: guard heldButton == nil else { return }
        case .drag: guard heldButton != nil else { return }
        case .release(let button): guard heldButton == button else { return }
        default: break
        }
        // A swipe can start in the letterbox. Momentum has no gesture phase and keeps its fraction.
        if case .scroll(_, true) = action { wheel = 0 }
        // NSView is bottom-up. The tablet and BVFB are top-down.
        var p = CGPoint(x: point.x, y: view.height - point.y)
        if heldButton != nil, let fit = HvfDisplayFit(viewSize: view, imageSize: image) {
            p = fit.clamped(p)
        }
        guard let xy = HvfDisplayCoordinates.absolutePointer(location: p, viewSize: view, imageSize: image)
        else {
            if case .release = action { releaseButton() }
            return
        }
        position = "\(xy.x)x\(xy.y)"
        switch action {
        case .move, .drag: send("POINTER move:\(position)")
        case .press(let button):
            modifiers(flags) // A modifier may already have been down when the viewer gained focus.
            heldButton = button
            send("POINTER \(button.rawValue):\(position)")
        case .release: releaseButton()
        case .scroll(let delta, _):
            if wheel * delta < 0 { wheel = 0 } // Don't cancel the first notch after reversing.
            wheel += delta
            let ticks = Int(min(127, max(-127, wheel)))
            wheel -= wheel.rounded(.towardZero)
            if ticks != 0 { send("POINTER scroll:\(ticks)@\(position)") }
        }
    }

    private func releaseButton() {
        guard heldButton != nil else { return }
        send("POINTER release:\(position)")
        heldButton = nil
    }

    func releaseAll() {
        releaseButton()
        for name in held.reversed() { hold(name, down: false) }
        wheel = 0
    }
}

// The app's presentation policy also depends on its Windows session. Give the shared
// presenter only the native pointer decision here; never draw a second, detached sprite.
struct HvfGuestCursorPresentation {
    let macCursor: Bool
    let sprite: CGRect? = nil
}

@MainActor
final class Viewer: NSView, NSWindowDelegate, NSApplicationDelegate {
    let guestCursor = HvfGuestCursorPresenter()
    private var display: ViewerDisplay!
    private var input: ViewerInput!
    private var image: CGImage?
    private var imageSize: CGSize { CGSize(width: image?.width ?? 0, height: image?.height ?? 0) }
    override var acceptsFirstResponder: Bool { true }
    private var focused: Bool { window?.isKeyWindow == true && window?.firstResponder === self }

    @objc func refresh() {
        guard let window, window.occlusionState.contains(.visible) else { return guestCursor.reset() }
        if let frame = display.next() {
            if image == nil { window.title = "BridgeVM Linux" }
            image = frame
            needsDisplay = true
        } else if !display.ready, image != nil {
            input.releaseAll()
            image = nil
            window.title = "BridgeVM Linux — waiting for display"
            needsDisplay = true
        }
        // Cursor changes need not publish a framebuffer. Both the view and its centred
        // image use the same letterbox margins, even though NSView is bottom-up.
        guard focused, let fit = HvfDisplayFit(viewSize: bounds.size, imageSize: imageSize)
        else { return guestCursor.reset() }
        guestCursor.refresh(path: display.cursorPath)
        let pointer = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let state = guestCursor.state
        let show = state?.visible == true && state?.shapeThisBoot == true && fit.shows(pointer)
        guestCursor.apply(HvfGuestCursorPresentation(macCursor: show), fit: fit, in: nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        if let image, let fit = HvfDisplayFit(viewSize: bounds.size, imageSize: imageSize) {
            NSGraphicsContext.current?.cgContext.draw(image, in: fit.rect)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // The viewer may see a Command shortcut without its flagsChanged or a later key-up.
        if event.modifierFlags.contains(.command) { input?.releaseAll() }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "q" || event.charactersIgnoringModifiers == "w" {
            window?.performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        // The Mac may swallow key-up events during a Command shortcut.
        if !focused || image == nil || event.modifierFlags.contains(.command) { input.releaseAll() }
        else { input.modifiers(event.modifierFlags) }
    }
    override func keyDown(with event: NSEvent) {
        guard focused, image != nil else { return }
        input.key(event, down: true)
    }
    override func keyUp(with event: NSEvent) { input.key(event, down: false) }

    private func releaseFocus() {
        input?.releaseAll()
        guestCursor.reset()
    }
    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        releaseFocus()
        return true
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        releaseFocus()
        super.viewWillMove(toWindow: newWindow)
    }
    func windowDidResignKey(_ notification: Notification) { releaseFocus() }
    func applicationWillResignActive(_ notification: Notification) { releaseFocus() }
    func applicationWillTerminate(_ notification: Notification) { releaseFocus() }
    func windowWillClose(_ notification: Notification) { releaseFocus(); NSApp.terminate(nil) }

    private func pointer(_ event: NSEvent, _ action: ViewerInput.Pointer) {
        guard let window, window.isKeyWindow else { return }
        if case .press = action, !event.modifierFlags.contains(.command), !focused {
            window.makeFirstResponder(self)
        }
        input.pointer(action, at: convert(event.locationInWindow, from: nil), view: bounds.size,
                      image: imageSize, flags: event.modifierFlags)
    }
    override func mouseMoved(with event: NSEvent) { pointer(event, .move) }
    override func mouseDragged(with event: NSEvent) { pointer(event, .drag) }
    override func rightMouseDragged(with event: NSEvent) { pointer(event, .drag) }
    override func mouseDown(with event: NSEvent) { pointer(event, .press(.left)) }
    override func rightMouseDown(with event: NSEvent) { pointer(event, .press(.right)) }
    override func mouseUp(with event: NSEvent) { pointer(event, .release(.left)) }
    override func rightMouseUp(with event: NSEvent) { pointer(event, .release(.right)) }
    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
        pointer(event, .press(.middle))
    }
    override func otherMouseDragged(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDragged(with: event) }
        pointer(event, .drag)
    }
    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseUp(with: event) }
        pointer(event, .release(.middle))
    }
    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 32 : 1)
        pointer(event, .scroll(delta, beginsGesture: event.phase.contains(.began)))
    }

    func attach(displayPath: String, control: ViewerControl) {
        display = ViewerDisplay(displayPath)
        input = ViewerInput { [weak self] line in
            do { try control.append(line) }
            catch { self?.window?.title = "Linux — input write failed; reopen the viewer" }
        }
    }

    func run(displayPath: String, control: ViewerControl) {
        attach(displayPath: displayPath, control: control)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "BridgeVM Linux — waiting for display"
        window.contentView = self
        window.delegate = self
        window.acceptsMouseMovedEvents = true
        window.makeFirstResponder(self)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.delegate = self
        NSApp.activate(ignoringOtherApps: true)
        let timer = Timer(timeInterval: 1.0 / 60, target: self, selector: #selector(refresh), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        withExtendedLifetime(window) { NSApp.run() }
    }
}

#if !VIEWER_TEST
@main
struct Main {
    @MainActor static func main() {
        let args = CommandLine.arguments
        guard args.count == 3 else { fputs("usage: viewer <display.fb> <input.ctl>\n", stderr); exit(2) }
        guard let control = ViewerControl(args[2]) else {
            fputs("viewer: expected a writable regular input.ctl file\n", stderr); exit(1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Viewer(frame: NSRect(x: 0, y: 0, width: 1024, height: 640))
            .run(displayPath: args[1], control: control)
    }
}
#endif
