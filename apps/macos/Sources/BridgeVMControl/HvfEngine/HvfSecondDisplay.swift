#if canImport(AppKit)
import AppKit
import SwiftUI

/// The guest's displays. The second is a virtio-gpu of its own (`--helper-second-display`), drawn to display2.fb.
enum HvfGuestDisplay {
    case first, second
    var framebuffer: String { self == .first ? "display.fb" : "display2.fb" }
    var cursor: String { self == .first ? HvfGuestCursorFile.name : "display2.cursor" }
    /// Before a pointer action's place, for the agent (bvagent-pointer-input.cs). The VMM's USB mouse reaches only
    /// Windows' primary display, so the second display takes no pointer without the agent.
    var place: String { self == .first ? "" : "2/" }
}

/// The second display of one session: its frames, its size and its window. The window opens beside the VM window once
/// Windows draws on the display, and closes with it or when Windows stops. That is before anyone signs in: Windows can
/// put the sign-in screen there and leave the first display black.
@MainActor
final class HvfSecondDisplay: NSObject, NSWindowDelegate {
    static let readyMarker = "display2"
    static func advertised(_ ready: String) -> Bool { ready.split(separator: " ").contains { $0 == readyMarker } }

    private unowned let session: HvfEngineSession
    private(set) lazy var frameSource = HvfFramebufferFrameSource(session: session, display: .second)
    /// The window's points; Windows keeps its own scale for this display.
    private(set) var resize = HvfDisplayResizeRequest()
    private(set) var window: NSWindow?
    /// Windows has drawn on the display in this run. Once is enough: a window the user closed stays closed.
    private(set) var drawn = false

    init(session: HvfEngineSession) { self.session = session }

    /// Guest Tools take its size.
    var available: Bool { session.config.usesSecondDisplay && session.guestSecondDisplay && session.serviceStarted }

    /// Each start of the agent: the display device starts at its default size.
    func windowsStarted() { resize.deviceRestarted() }

    /// Each poll of the session.
    func poll() {
        if !drawn, session.connectionState != .stopped, hasFrame {
            drawn = true
            if HvfDisplayWindowController.hasVisibleDisplay(for: session) { show() }
        }
        flushResize()
    }

    /// The frame count in the header of display2.fb, which each start of the VM makes anew.
    private var hasFrame: Bool {
        guard let path = frameSource.framebufferPath, let file = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: 24)) != nil, let count = try? file.read(upToCount: 8), count.count == 8 else { return false }
        return count.contains { $0 != 0 }
    }

    func show() {
        guard drawn else { return }
        let window = window ?? makeWindow()
        self.window = window
        window.orderFront(nil)
    }

    func close() { window?.close() }

    func windowsStopped() {
        drawn = false
        close()
    }

    func viewResized(to points: CGSize, settled: Bool) {
        resize.viewResized(to: .init(points: points, scale: 1), at: ProcessInfo.processInfo.systemUptime)
        if settled { resize.settle(); flushResize() }
    }

    /// The device reports the size, then the agent has Windows take it.
    func flushResize() {
        guard available, let size = resize.take(at: ProcessInfo.processInfo.systemUptime) else { return }
        let sent = session.appendVMMControl("RESIZE2 \(size.width)x\(size.height)")
            && session.sendCtl("DISPLAY2 \(size.width) \(size.height)")
        if sent { resize.didSend(size) } else { resize.sendFailed() }
    }

    private var frameName: String { HvfDisplayWindowPlacement(config: session.config).secondFrameName }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = session.displayTitle + " – Display 2"
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentView = FBLayerView(session: session, display: .second)
        // The Mac's other screen when there is one, else down and right of the VM window, which it would hide;
        // afterwards where the user left it.
        let first = session.frameSource.wholeView?.window
        if let screen = NSScreen.screens.first(where: { $0 != (first?.screen ?? NSScreen.main) }) {
            window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - window.frame.width / 2,
                                          y: screen.visibleFrame.midY - window.frame.height / 2))
        } else if let first {
            window.setFrameOrigin(NSPoint(x: first.frame.minX + 60, y: first.frame.minY - 60))
        } else {
            window.center()
        }
        window.setFrameUsingName(frameName)
        window.setFrameAutosaveName(frameName)
        window.delegate = self
        return window
    }

    /// The Virtual Machine menu acts on this VM from either window.
    func windowDidBecomeMain(_ notification: Notification) {
        if let state = menuState { HvfVirtualMachineMenuTarget.shared.became(state) }
    }

    func windowDidResignMain(_ notification: Notification) {
        if let state = menuState { HvfVirtualMachineMenuTarget.shared.resigned(state) }
    }

    private var menuState: HvfDisplayWindowState? {
        HvfDisplayWindowController.openStates.first { $0.session === session }
    }

    func windowWillClose(_ notification: Notification) {
        (window?.contentView as? FBLayerView)?.teardown()
        window?.delegate = nil
        window = nil
    }
}

extension FBLayerView {
    /// The VM's other display when the pointer is over its window, and the pointer's place there: a drag goes on from
    /// one display to the other, as between two monitors.
    func otherDisplay(at event: NSEvent) -> (view: FBLayerView, place: CGPoint)? {
        guard crop == nil, let session, session.config.usesSecondDisplay, let window else { return nil }
        let source = display == .first ? session.secondDisplay.frameSource : session.frameSource
        let screen = window.convertPoint(toScreen: event.locationInWindow)
        guard let other = source.wholeView, let otherWindow = other.window, windowNumberAt(screen) == otherWindow.windowNumber
        else { return nil }
        let place = other.convert(otherWindow.convertPoint(fromScreen: screen), from: nil)
        return other.bounds.contains(place) ? (other, place) : nil
    }
}

struct HvfSecondDisplayToggle: View {
    @ObservedObject var session: HvfEngineSession
    @Binding var isOn: Bool
    @State private var message: String?

    var body: some View {
        Toggle("Second display", isOn: Binding(get: { isOn }, set: update))
            .accessibilityIdentifier("bridgevm.runtime.second-display")
            .disabled(session.isSuspended || (session.persistsLibraryPreferences && !session.libraryPreferencesEditable))
            .alert("Second display", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            } message: {
                Text(message ?? "")
            }
        Text("Windows gets a second monitor in a window of its own, which you can move to another screen. App Windows isn’t available while this is on.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func update(_ enabled: Bool) {
        (isOn, message) = session.applySecondDisplayToggle(enabled)
    }
}

extension HvfEngineSession {
    /// What the toggle shows afterwards, plus any message.
    func applySecondDisplayToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        guard persistsLibraryPreferences else { return (enabled, nil) }
        if isSuspended { return (config.secondDisplay, HvfSuspend.resumeFirst) }
        let message = saveLibraryPreference("Second display", publish: publish) { $0.secondDisplayEnabled = enabled ? true : nil }
        return (config.libraryContext?.config.secondDisplayEnabled ?? false, message)
    }
}
#endif
