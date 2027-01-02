#if canImport(AppKit)
import AppKit
import Combine
import SwiftUI

/// The guest's displays. The second is a virtio-gpu of its own (`--helper-second-display`), drawn to display2.fb.
enum HvfGuestDisplay: CaseIterable {
    case first, second
    var framebuffer: String { self == .first ? "display.fb" : "display2.fb" }
    var cursor: String { self == .first ? HvfGuestCursorFile.name : "display2.cursor" }
    /// Before a pointer action's place, for the agent (bvagent-pointer-input.cs). The VMM's USB mouse reaches only
    /// Windows' primary display, so the second display takes no pointer without the agent.
    var place: String { self == .first ? "" : "2/" }
}

/// The VM window's capture notice at the top of the second display. Every click goes on to Windows.
private final class HvfSecondDisplayCaptureNotice: NSHostingView<HvfMouseCaptureText> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The second display of one session: its frames, its size and its window. The window opens beside the VM window once
/// Windows draws on the display, and closes with it or when Windows stops. That is before anyone signs in: Windows can
/// put the sign-in screen there and leave the first display black.
@MainActor
final class HvfSecondDisplay: NSObject, NSWindowDelegate {
    static let readyMarker = "display2"
    private static let windowSize = CGSize(width: 1280, height: 800)
    static func advertised(_ ready: String) -> Bool { ready.split(separator: " ").contains { $0 == readyMarker } }

    private unowned let session: HvfEngineSession
    private(set) lazy var frameSource = HvfFramebufferFrameSource(session: session, display: .second)
    /// The window's points, or with Retina resolution its backing pixels, as the first display's.
    private(set) var resize = HvfDisplayResizeRequest()
    private(set) var window: NSWindow?
    /// The open window's: where it is and whether it is full screen, apart from the VM window's.
    private var placement: HvfDisplayWindowPlacement?
    lazy var vmWindowPlacement: @MainActor () -> HvfDisplayWindowPlacement? = { [weak session] in
        session.flatMap { HvfDisplayWindowController.placement(for: $0) }
    }
    /// Where it is on Windows' desktop, in guest pixels, while App Windows lists the windows.
    var place: CGRect?
    /// Windows has drawn on the display in this run.
    private(set) var drawn = false
    /// The window has yet to open by itself in this run: it waits while the VM window is hidden or minimized, or App
    /// Windows is on. Opened once, by itself or from the menu, a window the user closed stays closed.
    private var opensWithVMWindow = false
    /// The VM window's capture notice, while this display has the mouse.
    private var captureNotice: NSView?
    private var captureObservation: AnyCancellable?
    /// The VM window's paused overlay, while the VM is paused.
    private var pausedOverlay: NSView?
    private var pauseObservation: AnyCancellable?

    init(session: HvfEngineSession) { self.session = session }

    /// Guest Tools take its size.
    var available: Bool { session.config.usesSecondDisplay && session.guestSecondDisplay && session.serviceStarted }

    /// Each start of the agent: the display device starts at its default size.
    func windowsStarted() { resize.deviceRestarted() }

    /// Each poll of the session.
    func poll() {
        if !drawn, session.connectionState != .stopped, hasFrame {
            drawn = true
            opensWithVMWindow = true
        }
        if opensWithVMWindow, HvfDisplayWindowController.hasVisibleDisplay(for: session) { show() }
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
        windowToShow(makeWindow: makeWindow)?.orderFront(nil)
    }

    /// The open window, or a new one from `makeWindow` around the display's view; tests pass one that never shows.
    func windowToShow(makeWindow: (FBLayerView) -> NSWindow) -> NSWindow? {
        guard drawn, session.appWindows == nil else { return nil } // App Windows shows its windows on their own
        opensWithVMWindow = false
        if let window { return window }
        let view = FBLayerView(session: session, display: .second)
        let window = makeWindow(view)
        self.window = window
        let placement = HvfDisplayWindowPlacement(config: session.config, display: .second)
        self.placement = placement
        placement.restore(window)
        window.delegate = self
        // The owner is set before `mouseCaptured` is published (captureMouse).
        captureObservation = session.$mouseCaptured.sink { [weak self, weak view] captured in
            MainActor.assumeIsolated {
                if let self, let view { self.showCaptured(captured && self.session.mouseCaptureOwner === view, over: view) }
            }
        }
        pauseObservation = session.$pause.map(\.holdsInput).removeDuplicates().sink { [weak self, weak view] paused in
            MainActor.assumeIsolated {
                if let self, let view { self.showPaused(paused, over: view) }
            }
        }
        placement.reenterFullScreen(window, after: vmWindowPlacement)
        return window
    }

    /// Made when it is needed: on macOS 15 a hosting view that began empty keeps its zero size.
    private func showCaptured(_ captured: Bool, over view: FBLayerView) {
        captureNotice?.removeFromSuperview()
        captureNotice = nil
        guard captured else { return }
        let notice = HvfSecondDisplayCaptureNotice(rootView: HvfMouseCaptureText())
        notice.sizingOptions = .intrinsicContentSize
        notice.translatesAutoresizingMaskIntoConstraints = false
        // In a narrow window the notice gives way, not the window.
        notice.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        add(notice, over: view)
        NSLayoutConstraint.activate([notice.topAnchor.constraint(equalTo: view.topAnchor),
                                     notice.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     notice.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor)])
        captureNotice = notice
    }

    private func showPaused(_ paused: Bool, over view: FBLayerView) {
        guard paused else {
            view.dismissPausedOverlay(pausedOverlay)
            pausedOverlay = nil
            return
        }
        guard pausedOverlay == nil else { return }
        let overlay = NSHostingView(rootView: HvfPausedDisplayOverlay(session: session, announces: false))
        overlay.frame = view.bounds
        overlay.autoresizingMask = [.width, .height]
        add(overlay, over: view)
        pausedOverlay = overlay
    }

    /// Above Windows' pointer too, a sublayer of the view's own layer (HvfGuestCursorPresenter.spriteClip).
    private func add(_ overlay: NSView, over view: FBLayerView) {
        overlay.wantsLayer = true
        view.addSubview(overlay)
        overlay.layer?.zPosition = view.guestCursor.spriteClip.zPosition + 1
    }

    func close() { window?.close() }

    func windowsStopped() {
        drawn = false
        opensWithVMWindow = false
        close()
    }

    func viewResized(to points: CGSize, scale: CGFloat = 1, settled: Bool) {
        resize.retina = session.config.retinaResizeSetting
        resize.viewResized(to: .init(points: points, scale: scale), at: ProcessInfo.processInfo.systemUptime)
        if settled { resize.settle(); flushResize() }
    }

    /// Leaving App Windows before the display ever had a window: its desktop no longer sets the size.
    func restoreWindowlessSize() {
        resize.viewClosed()
        guard resize.sent != windowlessSize else { return }
        resize.deviceRestarted()
        flushResize()
    }

    private var windowlessSize: HvfDisplayResizeRequest.Size? {
        HvfDisplayResizeRequest.size(for: .init(points: Self.windowSize, scale: 1), retina: session.config.retinaResizeSetting)
    }

    /// The Retina setting changed while Windows runs.
    func settingChanged() {
        resize.settingChanged(retina: session.config.retinaResizeSetting)
        flushResize()
    }

    /// The device reports the size, then the agent has Windows take it, and its scale. Windows can have the display off its
    /// desktop, and only the agent puts it back, when a size comes: at its start one goes out without a window too.
    func flushResize() {
        guard available, let size = resize.take(at: ProcessInfo.processInfo.systemUptime, fallback: windowlessSize) else { return }
        let sent = session.appendVMMControl("RESIZE2 \(size.width)x\(size.height)")
            && session.sendCtl("DISPLAY2 \(size.width) \(size.height)" + (size.scale.map { " \($0)" } ?? ""))
        if sent { resize.didSend(size) } else { resize.sendFailed() }
    }

    private func makeWindow(_ view: FBLayerView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.windowSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = session.displayTitle + " – Display 2"
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentView = view
        // The Mac's other screen when there is one, else down and right of the VM window, which it would hide;
        // afterwards where the user left it (HvfDisplayWindowPlacement).
        let first = session.frameSource.wholeView?.window
        if let screen = NSScreen.screens.first(where: { $0 != (first?.screen ?? NSScreen.main) }) {
            window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - window.frame.width / 2,
                                          y: screen.visibleFrame.midY - window.frame.height / 2))
        } else if let first {
            window.setFrameOrigin(NSPoint(x: first.frame.minX + 60, y: first.frame.minY - 60))
        } else {
            window.center()
        }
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

    func windowDidMove(_ notification: Notification) { if let window { placement?.frameChanged(window) } }

    func windowDidResize(_ notification: Notification) { if let window { placement?.frameChanged(window) } }

    func windowWillEnterFullScreen(_ notification: Notification) { placement?.willEnterFullScreen() }

    func windowDidEnterFullScreen(_ notification: Notification) { placement?.didEnterFullScreen() }

    func windowDidExitFullScreen(_ notification: Notification) { if let window { placement?.didExitFullScreen(window) } }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) { placement?.didExitFullScreen(window) }

    func windowWillClose(_ notification: Notification) {
        if let window { placement?.willClose(window) }
        placement = nil
        resize.viewClosed()
        // SERVICE can precede display2 support on resume. Keep the first windowless request due.
        if resize.sent == nil { resize.deviceRestarted() }
        (window?.contentView as? FBLayerView)?.teardown()
        pauseObservation = nil
        pausedOverlay?.removeFromSuperview()
        pausedOverlay = nil
        captureObservation = nil
        captureNotice?.removeFromSuperview()
        captureNotice = nil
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
#endif
