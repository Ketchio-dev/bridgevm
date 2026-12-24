#if canImport(AppKit)
import AppKit

/// Where a VM's display window was, and whether it was full screen, kept per VM in the app's defaults:
/// the frame under AppKit's frame name for the VM (a library VM by its id, the experimental entry under one
/// name of its own) and the full-screen flag beside it. A new window for the VM opens at that frame, so the
/// guest's first RESIZE asks for that content size. AppKit fits a frame saved on a screen that is gone onto
/// the screens there are, and keeps a shown window's title bar on screen. Full screen's frame is never saved,
/// only the window's own before and after it. Whether the VM was last left in App Windows is kept beside them, and
/// whether App Windows shows Windows' taskbar.
@MainActor
final class HvfDisplayWindowPlacement {
    let frameName: String
    /// The second display's window (HvfSecondDisplay).
    var secondFrameName: String { frameName + " second" }
    var fullScreenKey: String { frameName + " full screen" }
    var appWindowsKey: String { frameName + " app windows" }
    var taskbarKey: String { frameName + " taskbar" }
    /// From entering full screen until it is left again.
    private var inFullScreen = false
    /// A closing window may still leave full screen; the state it was closed in is the one to keep.
    private var closed = false

    init(config: HvfEngineConfig) {
        frameName = config.libraryContext.map { Self.frameName(slug: $0.config.slug) } ?? Self.experimentalName
    }

    /// Tests set their own: the defaults are shared by every test process on the Mac.
    static var experimentalName = "BridgeVM display experimental"

    nonisolated static func frameName(slug: String) -> String { "BridgeVM display vm " + slug }

    /// A deleted VM's window state goes with it: a new VM given the same name gets the same id.
    nonisolated static func forget(slug: String) {
        let name = frameName(slug: slug)
        NSWindow.removeFrame(usingName: name)
        NSWindow.removeFrame(usingName: name + " second")
        UserDefaults.standard.removeObject(forKey: name + " full screen")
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

    /// Once the window is shown: back to full screen if it was.
    func reenterFullScreen(_ window: NSWindow) {
        guard fullScreen else { return }
        DispatchQueue.main.async { [weak window] in
            guard let window, window.isVisible, !window.styleMask.contains(.fullScreen) else { return }
            window.toggleFullScreen(nil)
        }
    }

    func frameChanged(_ window: NSWindow) {
        guard !inFullScreen, !closed else { return }
        window.saveFrame(usingName: frameName)
    }

    func willEnterFullScreen() { inFullScreen = true }

    func didEnterFullScreen() {
        guard !closed else { return }
        UserDefaults.standard.set(true, forKey: fullScreenKey)
    }

    /// Left full screen, or failed to enter it.
    func didExitFullScreen(_ window: NSWindow) {
        inFullScreen = false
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
