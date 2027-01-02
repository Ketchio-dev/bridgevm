#if canImport(AppKit)
import AppKit
import Combine
import SwiftUI

/// App Windows' real Mac windows: a borderless window per guest window, showing its crop of the session's frames;
/// an owned window or popup is a child window of its owner's.
/// Windows draws the title bar, buttons and frame inside the crop, so moving, resizing and closing happen there:
/// the crop takes in the invisible border around the frame that Windows resizes a window from, see-through on the
/// Mac. The Mac window follows the guest's moves and window lists.
@MainActor
final class HvfAppWindowsFactory: HvfAppWindowFactory {
    private weak var session: HvfEngineSession?

    init(session: HvfEngineSession) { self.session = session }

    func makeWindow(for window: HvfAppWindow, frame: CGRect, crop: CGRect, owner: (any HvfAppMacWindow)?,
                    act: @escaping @MainActor (HvfAppWindowAction) -> Void) -> any HvfAppMacWindow {
        HvfAppMacNSWindow(session: session, window: window, frame: frame, crop: crop,
                          parent: (owner as? HvfAppMacNSWindow)?.window, act: act)
    }
}

/// The drop notice in an app window, its capsule only: as in the VM window, only a failed one (its close button) takes
/// clicks; any other click goes to Windows.
private final class HvfAppDropNoticeHost: NSHostingView<HvfFileDropNoticeView> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        rootView.drops.notice?.failed == true ? super.hitTest(point) : nil
    }
}

/// A borderless window that can still be key and main, so keyboard input and the Window menu work.
private final class HvfAppBorderlessWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// ⌘M and Window › Minimize: AppKit's performMiniaturize does nothing for a window without a minimize button, and
    /// Windows draws this one's. Minimized here, the guest window is minimized too (windowDidMiniaturize).
    override func performMiniaturize(_ sender: Any?) {
        guard styleMask.contains(.miniaturizable) else { return super.performMiniaturize(sender) }
        miniaturize(sender)
    }

    /// File › Close: AppKit greys it out and its performClose gives up without a close button. The delegate asks
    /// Windows to close the window (windowShouldClose: WINCLOSE) and the Mac window goes when Windows' does. (⌘W
    /// itself reaches Windows as Ctrl+W.)
    override func performClose(_ sender: Any?) {
        if delegate?.windowShouldClose?(self) ?? true { close() }
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(performClose(_:)) || super.validateMenuItem(item)
    }

    /// AppKit keeps a press within the last few points inside a resizable window's edge for a resize of its own, and a
    /// borderless window's view never gets it. Windows' resize border lies there (the crop's see-through margin), and
    /// the window is resizable only for Window › Move & Resize and other Mac tiling (allowResize): the press goes to
    /// the view, and on to Windows.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { pressFrame = frame }
        guard event.type == .leftMouseDown, resizes else {
            super.sendEvent(event)
            // Moved, not resized, since the press: Windows followed a drag of its title bar.
            if event.type == .leftMouseUp, frame.origin != pressFrame.origin, frame.size == pressFrame.size {
                onDragged?(convertPoint(toScreen: event.locationInWindow))
            }
            return
        }
        styleMask.remove(.resizable)
        super.sendEvent(event)
        if resizes { styleMask.insert(.resizable) } // a list read during the press may have said otherwise
    }

    private var pressFrame = NSRect.zero
    var onDragged: ((NSPoint) -> Void)?

    /// Resizable on the Mac (allowResize), but for the press `sendEvent` hands to the view.
    var resizes = false {
        didSet { if resizes { styleMask.insert(.resizable) } else { styleMask.remove(.resizable) } }
    }
}

@MainActor
final class HvfAppMacNSWindow: NSObject, HvfAppMacWindow, NSWindowDelegate {
    /// The VM of the app window in front of BridgeVM's windows, if any (the Dock icon's Start goes there).
    static func frontSession() -> HvfEngineSession? {
        NSApp.orderedWindows.lazy.compactMap { ($0.contentView as? FBLayerView)?.session }.first
    }

    fileprivate let window: NSWindow
    let view: FBLayerView?
    private let act: @MainActor (HvfAppWindowAction) -> Void
    /// While AppKit miniaturizes or restores to follow the guest, the delegate reports nothing back.
    private var following = false
    private var icon: NSImage?
    /// While any app window is placed where Windows has it (AppKit moves child windows with their parent), and the
    /// frame this one was last placed at: a move or resize the Mac made itself is told to Windows (`.moved`) once it
    /// settles for `reportDelay` (Window › Center animates through two dozen frames).
    private static var placing = 0
    static var reportDelay: TimeInterval = 0.15
    private var placedFrame: CGRect
    private var report: DispatchWorkItem?
    /// Where Windows' latest row puts the window. A move the Mac told Windows ends there `answerWait` after Windows
    /// answered it (`windowsAnswered`), if the Mac window is elsewhere then: Windows kept a frame of its own (a window
    /// that cannot be that small), or macOS put a window it had just tiled back at its tile once more after the Mac
    /// window followed Windows' answer. Not while a move waits for its answer (`asked`: held behind typed text, or
    /// Windows is slow) or another one settles.
    private var windowsFrame: CGRect
    static var answerWait: TimeInterval = 1
    private var answerCheck: DispatchWorkItem?
    private var asked = false
    /// While the VM is paused, the VM window's paused overlay (dimmed, Resume) over the visible frame: the VM window is
    /// hidden in App Windows. Popups get none.
    private(set) var pausedOverlay: NSView?
    private var pauseObservation: AnyCancellable?
    /// After Finder files were dropped here, the VM window's copy notice at the bottom of the visible frame until it
    /// goes: the VM window, and the guest desktop the files are copied to, are hidden in App Windows. It moves to the
    /// next app window files are dropped on, or to the notice panel when this one closes or is minimized.
    private(set) var dropNotice: NSView?
    private var dropPlace: (midX: NSLayoutConstraint, bottom: NSLayoutConstraint)?
    private var dropObservation: AnyCancellable?
    /// The VM window's margin around the notice (HvfFileDropNoticeView), kept here outside the notice.
    private static let dropGap: CGFloat = 12

    /// An owned window or popup is a child of `parent`, its owner's window, and is not miniaturized on its own.
    init(session: HvfEngineSession?, window guest: HvfAppWindow, frame: CGRect, crop: CGRect, parent: NSWindow?,
         act: @escaping @MainActor (HvfAppWindowAction) -> Void) {
        self.act = act
        let rect = Self.placed(frame, guest)
        let style: NSWindow.StyleMask = parent == nil && !guest.popup ? [.borderless, .miniaturizable] : .borderless
        // A popup (a menu, a drop-down list, a shell flyout, the taskbar) is a plain borderless window, never key: the
        // keyboard stays with the key window. Nor is it minimized (Window › Minimize All): it is no app window.
        window = guest.popup ? NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
            : HvfAppBorderlessWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
        // Always a crop: a view without one would ask the guest to take its size.
        let crop = guest.minimized ? CGRect(x: 0, y: 0, width: 800, height: 600) : crop
        let view = session.map { FBLayerView(session: $0, crop: crop, display: guest.display) }
        view?.visibleFrame = guest.minimized ? nil : guest.guestFrame
        self.view = view
        placedFrame = rect
        windowsFrame = rect
        super.init()
        window.title = guest.title
        window.isReleasedWhenClosed = false
        Self.showResizeBorder(window)
        let cycle: NSWindow.CollectionBehavior = guest.popup ? .ignoresCycle : .participatesInCycle
        window.collectionBehavior = [.managed, cycle, .fullScreenNone]
        window.delegate = self
        (window as? HvfAppBorderlessWindow)?.onDragged = { [weak self] in self?.act(.dragged($0)) }
        // Minimized before App Windows opened: there is no picture of it, and its view showed the desktop's corner in
        // the Dock.
        if guest.minimized { window.miniwindowImage = NSApp.applicationIconImage }
        if let view {
            window.contentView = view
            window.initialFirstResponder = view
        }
        window.orderFront(nil)
        parent?.addChildWindow(window, ordered: .above)
        allowResize(guest)
        // Borderless windows are not listed in the Window menu on their own; popups are not listed.
        if !guest.popup { NSApp.addWindowsItem(window, title: guest.title, filename: false) }
        if guest.minimized { follow { window.miniaturize(nil) } }
        if let session, !guest.popup {
            pauseObservation = session.$pause.map(\.holdsInput).removeDuplicates().sink { [weak self] paused in
                MainActor.assumeIsolated { self?.showPaused(paused, session: session) }
            }
        }
        if let session { view?.onFileDrop = { [weak self] in self?.showDropNotice(session.fileDrops) } }
    }

    /// The notice's capsule only, `dropGap` above the bottom centre of the visible frame (HvfAppDropNoticeHost).
    private func showDropNotice(_ drops: HvfFileDropQueue) {
        guard dropNotice == nil, drops.notice != nil, let view else { return }
        let notice = HvfAppDropNoticeHost(rootView: HvfFileDropNoticeView(drops: drops, margin: 0))
        notice.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(notice)
        let visible = view.visibleBounds, gap = Self.dropGap
        let place = (midX: notice.centerXAnchor.constraint(equalTo: view.leadingAnchor, constant: visible.midX),
                     bottom: notice.bottomAnchor.constraint(equalTo: view.topAnchor, constant: visible.maxY - gap))
        NSLayoutConstraint.activate([place.midX, place.bottom,
                                     notice.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -2 * gap)])
        dropNotice = notice
        dropPlace = place
        let me = ObjectIdentifier(self)
        drops.noticeWindow = me
        dropObservation = drops.$noticeWindow.first { $0 != me }.sink { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dropNotice?.removeFromSuperview()
                self?.dropNotice = nil
                self?.dropPlace = nil
            }
        }
    }

    /// The notice panel shows the copy from here on.
    private func releaseDropNotice() {
        if dropNotice != nil { view?.session?.fileDrops.noticeWindow = nil }
    }

    private func showPaused(_ paused: Bool, session: HvfEngineSession) {
        guard let view else { return }
        guard paused else {
            view.dismissPausedOverlay(pausedOverlay)
            pausedOverlay = nil
            return
        }
        guard pausedOverlay == nil else { return }
        let overlay = NSHostingView(rootView: HvfPausedDisplayOverlay(session: session))
        overlay.frame = view.visibleBounds
        overlay.autoresizingMask = [.width, .height]
        view.addSubview(overlay)
        pausedOverlay = overlay
    }

    func update(_ guest: HvfAppWindow, frame: CGRect, crop: CGRect) {
        if window.title != guest.title {
            window.title = guest.title
            if !guest.popup { NSApp.changeWindowsItem(window, title: guest.title, filename: false) }
        }
        allowResize(guest)
        if guest.minimized {
            if !window.isMiniaturized { follow { window.miniaturize(nil) } }
            return // Windows' parked placeholder is no frame to show
        }
        if window.isMiniaturized { follow { window.deminiaturize(nil) } }
        window.miniwindowImage = icon // for the next time; without one, its own picture
        let shape = view.map { Self.shape($0.visibleFrame, in: $0.crop) }
        view?.show(display: guest.display)
        view?.crop = crop
        view?.visibleFrame = guest.guestFrame
        windowsFrame = frame
        if window.frame != frame { place { window.setFrame(frame, display: true) } }
        placedFrame = window.frame
        if let view {
            pausedOverlay?.frame = view.visibleBounds
            let visible = view.visibleBounds
            dropPlace?.midX.constant = visible.midX
            dropPlace?.bottom.constant = visible.maxY - Self.dropGap
        }
        if let shape, shape != Self.shape(guest.guestFrame, in: crop) {
            window.invalidateShadow() // it follows the opaque part, not the see-through border
        }
    }

    /// A top-level app window Windows lets the user resize is resizable on the Mac too, so Window › Move & Resize, Fill
    /// and other Mac tiling change its size, not only its place (the new frame goes to Windows, `reportFrame`). Its
    /// edges stay Windows': a borderless window has no resize border of its own.
    private func allowResize(_ guest: HvfAppWindow) {
        guard let window = window as? HvfAppBorderlessWindow else { return } // a popup: never
        let resizable = guest.resizable && !guest.popup && window.parent == nil
        if window.resizes != resizable { window.resizes = resizable }
    }

    /// See-through where the view masks the crop (Windows' invisible resize border around the visible frame), with
    /// the opaque part's shadow, and taking the pointer there all the same: AppKit passes a click on a clear pixel of a
    /// window that is not opaque through to the window below, unless the window is told not to ignore mouse events.
    static func showResizeBorder(_ window: NSWindow) {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = false
        window.hasShadow = true
    }

    /// The visible frame's place in the crop, and the crop's size.
    private static func shape(_ visible: CGRect?, in crop: CGRect?) -> [CGRect?] {
        [visible?.offsetBy(dx: -(crop?.minX ?? 0), dy: -(crop?.minY ?? 0)), crop.map { CGRect(origin: .zero, size: $0.size) }]
    }

    func order(behind other: any HvfAppMacWindow) {
        guard let other = other as? HvfAppMacNSWindow, other.window.isVisible, window.isVisible else { return }
        window.order(.below, relativeTo: other.window.windowNumber)
    }

    func orderFront() {
        guard window.isVisible, !window.isMiniaturized else { return }
        window.orderFront(nil)
    }

    func discardMarkedText() {
        if let view, view.hasMarkedText() { view.cancelTextComposition() }
    }

    func activate() -> Bool {
        guard NSApp.isActive, !window.isKeyWindow, !window.isMiniaturized else { return false }
        follow { window.makeKeyAndOrderFront(nil) }
        return window.isKeyWindow
    }

    func close() {
        report?.cancel()
        report = nil
        answerCheck?.cancel()
        answerCheck = nil
        pauseObservation = nil
        releaseDropNotice()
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
        place(change)
        following = false
    }

    private func place(_ change: () -> Void) {
        Self.placing += 1
        defer { Self.placing -= 1 }
        change()
    }

    /// Moved or resized by the Mac, not to follow Windows: a top-level app window tells Windows its new frame once it
    /// settles, unless Windows placed it since. Owned windows and popups follow their owner or Windows only.
    private func reportFrame() {
        guard Self.placing == 0, !following, window is HvfAppBorderlessWindow, window.parent == nil else { return }
        report?.cancel()
        answerCheck?.cancel() // a new move: its own answer decides
        answerCheck = nil
        let report = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.reportSettledFrame() } }
        self.report = report
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reportDelay, execute: report)
    }

    private func reportSettledFrame() {
        report = nil
        guard Self.placing == 0, window.isVisible, !window.isMiniaturized, window.frame != placedFrame else { return }
        placedFrame = window.frame
        asked = true
        act(.moved(window.frame))
    }

    /// The Dock's own picture of it is taken after Windows minimized it, and shows what was behind it.
    func setIcon(_ image: CGImage) {
        icon = NSImage(cgImage: image, size: .zero)
        window.miniwindowImage = icon
    }

    func windowsAnswered() {
        asked = false
        guard report == nil else { return }
        answerCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.endAtWindowsFrame() } }
        answerCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.answerWait, execute: check)
    }

    private func endAtWindowsFrame() {
        answerCheck = nil
        guard !asked, report == nil, Self.placing == 0, window.isVisible, !window.isMiniaturized,
              window.frame != windowsFrame else { return }
        place { window.setFrame(windowsFrame, display: true) }
        placedFrame = window.frame
    }

    func windowDidMove(_ notification: Notification) { reportFrame() }

    func windowDidResize(_ notification: Notification) { reportFrame() }

    func windowDidBecomeKey(_ notification: Notification) {
        if let view { window.makeFirstResponder(view) }
        if !following { act(.becameKey) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        act(.close)
        return false
    }

    func windowDidMiniaturize(_ notification: Notification) {
        releaseDropNotice()
        if !following { act(.miniaturize) }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if !following { act(.deminiaturize) }
    }
}
#endif
