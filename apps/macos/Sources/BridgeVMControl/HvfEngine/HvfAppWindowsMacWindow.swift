#if canImport(AppKit)
import AppKit

/// App Windows' real Mac windows: a borderless window per guest window, showing its crop of the session's frames;
/// an owned window or popup is a child window of its owner's.
/// Windows draws the title bar, buttons and frame inside the crop, so moving, resizing and closing happen there;
/// the Mac window follows the next window list.
@MainActor
final class HvfAppWindowsFactory: HvfAppWindowFactory {
    private weak var session: HvfEngineSession?

    init(session: HvfEngineSession) { self.session = session }

    func makeWindow(for window: HvfAppWindow, frame: CGRect, owner: (any HvfAppMacWindow)?,
                    act: @escaping @MainActor (HvfAppWindowAction) -> Void) -> any HvfAppMacWindow {
        HvfAppMacNSWindow(session: session, window: window, frame: frame, parent: (owner as? HvfAppMacNSWindow)?.window,
                          act: act)
    }
}

/// A borderless window that can still be key and main, so keyboard input and the Window menu work.
private final class HvfAppBorderlessWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class HvfAppMacNSWindow: NSObject, HvfAppMacWindow, NSWindowDelegate {
    fileprivate let window: NSWindow
    private let view: FBLayerView?
    private let act: @MainActor (HvfAppWindowAction) -> Void
    /// While AppKit miniaturizes or restores to follow the guest, the delegate reports nothing back.
    private var following = false

    /// An owned window or popup is a child of `parent`, its owner's window, and is not miniaturized on its own.
    init(session: HvfEngineSession?, window guest: HvfAppWindow, frame: CGRect, parent: NSWindow?,
         act: @escaping @MainActor (HvfAppWindowAction) -> Void) {
        self.act = act
        let rect = Self.placed(frame, guest)
        let style: NSWindow.StyleMask = parent == nil ? [.borderless, .miniaturizable] : .borderless
        // A popup (a menu, a drop-down list, a shell flyout) is a plain borderless window, never key: the keyboard stays
        // with the key window.
        window = guest.popup ? NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
            : HvfAppBorderlessWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
        // Always a crop: a view without one would ask the guest to take its size.
        let crop = guest.minimized ? CGRect(x: 0, y: 0, width: 800, height: 600) : guest.guestFrame
        view = session.map { FBLayerView(session: $0, crop: crop) }
        super.init()
        window.title = guest.title
        window.isReleasedWhenClosed = false
        window.hasShadow = true
        let cycle: NSWindow.CollectionBehavior = guest.popup ? .ignoresCycle : .participatesInCycle
        window.collectionBehavior = [.managed, cycle, .fullScreenNone]
        window.delegate = self
        if let view {
            window.contentView = view
            window.initialFirstResponder = view
        }
        window.orderFront(nil)
        parent?.addChildWindow(window, ordered: .above)
        // Borderless windows are not listed in the Window menu on their own; popups are not listed.
        if !guest.popup { NSApp.addWindowsItem(window, title: guest.title, filename: false) }
        if guest.minimized { follow { window.miniaturize(nil) } }
    }

    func update(_ guest: HvfAppWindow, frame: CGRect) {
        if window.title != guest.title {
            window.title = guest.title
            if !guest.popup { NSApp.changeWindowsItem(window, title: guest.title, filename: false) }
        }
        if guest.minimized {
            if !window.isMiniaturized { follow { window.miniaturize(nil) } }
            return // Windows' parked placeholder is no frame to show
        }
        if window.isMiniaturized { follow { window.deminiaturize(nil) } }
        view?.crop = guest.guestFrame
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    func order(behind other: any HvfAppMacWindow) {
        guard let other = other as? HvfAppMacNSWindow, other.window.isVisible, window.isVisible else { return }
        window.order(.below, relativeTo: other.window.windowNumber)
    }

    func activate() {
        guard NSApp.isActive, !window.isKeyWindow, !window.isMiniaturized else { return }
        follow { window.makeKeyAndOrderFront(nil) }
    }

    func close() {
        window.parent?.removeChildWindow(window)
        NSApp.removeWindowsItem(window)
        view?.teardown()
        window.delegate = nil
        window.close()
    }

    /// A window that first appears minimized has no real frame yet; it gets a modest one where it would restore.
    private static func placed(_ frame: CGRect, _ guest: HvfAppWindow) -> CGRect {
        guard guest.minimized, let screen = NSScreen.main?.visibleFrame else { return frame }
        return CGRect(x: screen.midX - 400, y: screen.midY - 300, width: 800, height: 600)
    }

    private func follow(_ change: () -> Void) {
        following = true
        change()
        following = false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let view { window.makeFirstResponder(view) }
        if !following { act(.becameKey) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        act(.close)
        return false
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if !following { act(.miniaturize) }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if !following { act(.deminiaturize) }
    }
}
#endif
