#if canImport(AppKit)
import AppKit

/// Where a VM's display window was, and whether it was full screen, kept per VM in the app's defaults:
/// the frame under AppKit's frame name for the VM (a library VM by its id, the experimental entry under one
/// name of its own) and the full-screen flag beside it. A new window for the VM opens at that frame, so the
/// guest's first RESIZE asks for that content size. AppKit fits a frame saved on a screen that is gone onto
/// the screens there are, and keeps a shown window's title bar on screen. Full screen's frame is never saved,
/// only the window's own before and after it. Whether the VM was last left in App Windows is kept beside them, and
/// whether App Windows shows Windows' taskbar. The second display's window (HvfSecondDisplay) has a frame and a flag of
/// its own.
@MainActor
final class HvfDisplayWindowPlacement {
    let frameName: String
    var fullScreenKey: String { frameName + " full screen" }
    var appWindowsKey: String { frameName + " app windows" }
    var taskbarKey: String { frameName + " taskbar" }
    /// From entering full screen until it is left again.
    private var inFullScreen = false
    /// From asking for full screen until macOS has finished or refused it, and what waits for that.
    private var entering = false
    private var afterEntering: [@MainActor () -> Void] = []
    /// A closing window may still leave full screen; the state it was closed in is the one to keep.
    private var closed = false

    init(config: HvfEngineConfig, display: HvfGuestDisplay = .first) {
        let name = config.libraryContext.map { Self.frameName(slug: $0.config.slug) } ?? Self.experimentalName
        frameName = display == .first ? name : name + " second"
    }

    /// Tests set their own: the defaults are shared by every test process on the Mac.
    static var experimentalName = "BridgeVM display experimental"

    nonisolated static func frameName(slug: String) -> String { "BridgeVM display vm " + slug }

    /// A deleted VM's window state goes with it: a new VM given the same name gets the same id.
    static func forget(slug: String) {
        let name = frameName(slug: slug)
        NSWindow.removeFrame(usingName: name)
        NSWindow.removeFrame(usingName: name + " second")
        UserDefaults.standard.removeObject(forKey: name + " full screen")
        UserDefaults.standard.removeObject(forKey: name + " second full screen")
        UserDefaults.standard.removeObject(forKey: name + " app windows")
        UserDefaults.standard.removeObject(forKey: name + " taskbar")
    }

    /// Whether the VM's window was full screen when it was last closed or the app quit.
    var fullScreen: Bool { UserDefaults.standard.bool(forKey: fullScreenKey) }

    /// The user entered App Windows for the VM and has not left it (Virtual Machine > Enter/Leave App Windows). A run
    /// ending or Windows restarting leaves it set.
    var appWindows: Bool {
        get { UserDefaults.standard.bool(forKey: appWindowsKey) }
        set { UserDefaults.standard.set(newValue, forKey: appWindowsKey) }
    }

    /// The user showed Windows' taskbar in App Windows (Virtual Machine > Show Windows Taskbar) and has not hidden it.
    var taskbar: Bool {
        get { UserDefaults.standard.bool(forKey: taskbarKey) }
        set { UserDefaults.standard.set(newValue, forKey: taskbarKey) }
    }

    /// The saved frame, if there is one; the window keeps the frame it has otherwise.
    func restore(_ window: NSWindow) {
        window.setFrameUsingName(frameName)
    }

    /// Step off matching top left corners, down and right when possible. Keep a window that fits on its
    /// screen there rather than pushing it across a screen edge or under the Dock or menu bar.
    static func origin(of frame: NSRect, clearOf others: [NSRect],
                       visibleFrames: [NSRect] = NSScreen.screens.map(\.visibleFrame)) -> NSPoint {
        func cascade(_ dx: CGFloat, _ dy: CGFloat) -> NSRect {
            var next = frame
            while others.contains(where: { abs($0.minX - next.minX) < 1 && abs($0.maxY - next.maxY) < 1 }) {
                next = next.offsetBy(dx: dx, dy: dy)
            }
            return next
        }
        let usual = cascade(28, -28)
        if let screen = visibleFrames.first(where: { $0.contains(frame) }), !screen.contains(usual) {
            for (dx, dy): (CGFloat, CGFloat) in [(-28, -28), (28, 28), (-28, 28), (0, -28), (0, 28), (28, 0), (-28, 0)] {
                let next = cascade(dx, dy)
                if screen.contains(next) { return next.origin }
            }
        }
        return usual.origin
    }

    /// Once the window is shown: back to full screen if it was. macOS can refuse a window while another one is on its
    /// way, so the second display's waits for the VM window's (`vmWindow`).
    func reenterFullScreen(_ window: NSWindow, after vmWindow: @escaping @MainActor () -> HvfDisplayWindowPlacement? = { nil }) {
        guard fullScreen else { return }
        entering = true
        let enter: @MainActor () -> Void = { [weak self, weak window] in
            guard let self else { return }
            guard let window, window.isVisible, !inFullScreen, !window.styleMask.contains(.fullScreen) else { return enteringEnded() }
            window.toggleFullScreen(nil)
        }
        DispatchQueue.main.async {
            if let first = vmWindow(), first.entering { first.afterEntering.append(enter) } else { enter() }
        }
    }

    private func enteringEnded() {
        entering = false
        let waiting = afterEntering
        afterEntering = []
        for next in waiting { DispatchQueue.main.async { next() } }
    }

    func frameChanged(_ window: NSWindow) {
        guard !inFullScreen, !closed else { return }
        window.saveFrame(usingName: frameName)
    }

    func willEnterFullScreen() {
        inFullScreen = true
        entering = true
    }

    func didEnterFullScreen() {
        enteringEnded()
        guard !closed else { return }
        UserDefaults.standard.set(true, forKey: fullScreenKey)
    }

    /// Left full screen, or failed to enter it.
    func didExitFullScreen(_ window: NSWindow) {
        inFullScreen = false
        enteringEnded()
        guard !closed else { return }
        UserDefaults.standard.set(false, forKey: fullScreenKey)
        frameChanged(window)
    }

    func willClose(_ window: NSWindow) {
        frameChanged(window)
        closed = true
    }
}
#endif
