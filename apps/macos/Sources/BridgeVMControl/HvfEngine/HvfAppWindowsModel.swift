import Compression
import CoreGraphics
import Foundation
import BridgeVMWindowProtocol

/// App Windows: each Windows app window is a Mac window of its own and the Windows taskbar is hidden, unless the user
/// shows it: then it is a Mac window at the bottom of the screen, with the tray's icons and their menus.
/// The words and guest verbs live here; HvfAppWindowsController runs the mode.
enum HvfAppWindows {
    /// The mode's name everywhere it is shown; the operator chooses the final one.
    static let displayName = "App Windows"
    static func menuTitle(on: Bool) -> String { (on ? "Leave " : "Enter ") + displayName }
    static func taskbarMenuTitle(shown: Bool) -> String { (shown ? "Hide" : "Show") + " Windows Taskbar" }

    static let listFailedNotice = "\(displayName) ended because BridgeVM couldn’t get the window list from Windows."
    static let notEnteredNotice = "BridgeVM couldn’t switch to \(displayName). Try again after Windows finishes starting."
    /// With no Windows window open (Windows restarted, or its last app closed), App Windows shows nothing of the VM.
    static let emptyNotice = "No Windows app is open. Click BridgeVM in the Dock to open Start, or press "
        + "Control-Command-C to show the Windows desktop."
    /// The same while the VM is paused: the Dock opens no Start then, and the strip offers Resume.
    static let emptyPausedNotice = "Windows is paused, and no Windows app is open. Resume it, or press "
        + "Control-Command-C to show the Windows desktop."

    /// A window taken to another Mac display comes back: the Windows desktop is as large as one display.
    static let oneDisplayNotice = "\(displayName) shows Windows on one Mac display at a time, so this window can’t move "
        + "to the other display alone."
    static let twoDisplaysHint = " To use both, shut Windows down and turn on Second display in Settings."
    static let moveAllTitle = "Move All Windows There"

    /// `WINICON <hwnd>`: the agent answers with the icon of the window's app (bv-window-inventory.cs, WindowIcon).
    static let iconVerb = "WINICON "
    static let iconSide = 128

    /// The icon from the agent's answer: base64 of deflated BGRA pixels, premultiplied. Guest bytes: only a picture of
    /// exactly that size counts, and nothing past it is unpacked.
    static func icon(_ base64: String) -> CGImage? {
        guard base64.utf8.count <= 4 * iconSide * iconSide * 2, let packed = Data(base64Encoded: base64), !packed.isEmpty
        else { return nil }
        let size = iconSide * iconSide * 4
        var pixels = Data(count: size + 1)
        let count = pixels.withUnsafeMutableBytes { to in
            packed.withUnsafeBytes { from in
                compression_decode_buffer(to.bindMemory(to: UInt8.self).baseAddress!, size + 1,
                                          from.bindMemory(to: UInt8.self).baseAddress!, packed.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard count == size, let provider = CGDataProvider(data: pixels.prefix(size) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little)
        return CGImage(width: iconSide, height: iconSide, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: iconSide * 4,
                       space: space, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }

    /// The guest verb for what the user did to a Mac window. A miniaturize or restore the Mac window made to follow
    /// the guest (its last listed state already says so) sends nothing.
    static func verb(for action: HvfAppWindowAction, on window: HvfAppWindow) -> String? {
        switch action {
        // A minimized window: Windows refuses it the foreground, and its restore (deminiaturize) brings it forward.
        case .becameKey: return window.minimized ? nil : "WINFOCUS \(window.id)"
        case .close: return "WINCLOSE \(window.id)"
        case .miniaturize: return window.minimized ? nil : "WINMIN \(window.id)"
        case .deminiaturize: return window.minimized ? "WINRESTORE \(window.id)" : nil
        case .moved, .dragged: return nil // HvfAppWindowsController.act: it takes the desktop
        }
    }

    /// The listed windows that get a Mac window, in the list's order: every top-level window (a popup without an owner,
    /// an open shell flyout such as Start, too), and an owned window or popup while its owner is listed and not
    /// minimized. A popup entirely inside its owner needs none: the owner's crop already shows it.
    static func shown(_ records: [GuestWindowRecord]) -> [HvfAppWindow] { shown(records.map(HvfAppWindow.init)) }

    static func shown(_ all: [HvfAppWindow]) -> [HvfAppWindow] {
        let owners = Dictionary(all.filter { $0.owner == nil && !$0.minimized }.map { ($0.id, $0.guestFrame) },
                                uniquingKeysWith: { first, _ in first })
        return all.filter { window in
            guard let owner = window.owner else { return true }
            guard let ownerFrame = owners[owner], !window.minimized else { return false }
            return !(window.popup && ownerFrame.contains(window.guestFrame))
        }
    }

    /// What the Mac windows do to follow a new list: close the gone, then open the new and update the moved,
    /// renamed, minimized or restored from back to front (the list is front first), so the front one ends on top.
    /// Top-level windows go first, so an owned window's owner has its Mac window. A window that becomes or stops being
    /// owned or a popup is made again, and so are the windows it owns, as children of its new Mac window.
    static func changes(from old: [HvfAppWindow], to new: [HvfAppWindow]) -> [HvfAppWindowsChange] {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let listed = Set(new.map(\.id))
        var changes: [HvfAppWindowsChange] = old.filter { !listed.contains($0.id) }.map { .close(id: $0.id) }
        // AppKit moves a child window with its parent; Windows leaves an owned window where it is.
        let moved = Set(new.filter { (before[$0.id]?.guestFrame ?? $0.guestFrame) != $0.guestFrame }.map(\.id))
        var remade: Set<String> = []
        for window in new.reversed().filter({ $0.owner == nil }) + new.reversed().filter({ $0.owner != nil }) {
            guard let previous = before[window.id] else { changes.append(.open(window)); continue }
            if previous.owner != window.owner || previous.popup != window.popup
                || window.owner.map(remade.contains) == true {
                remade.insert(window.id)
                changes += [.close(id: window.id), .open(window)] // a child or a popup from the start
            } else if previous != window || window.owner.map(moved.contains) == true {
                changes.append(.update(window))
            }
        }
        return changes
    }
}

/// What the user did to an App Windows Mac window; the controller sends the guest verb (HvfAppWindows.verb).
enum HvfAppWindowAction: Equatable {
    case becameKey, close, miniaturize, deminiaturize
    /// The Mac moved or resized the window (Window › Center, a window manager) and the move settled: its frame, in
    /// screen points.
    case moved(CGRect)
    /// A drag moved the window in Windows and ended here, in screen points: maybe on another Mac display.
    case dragged(CGPoint)
}

/// One guest app window as App Windows shows it.
struct HvfAppWindow: Equatable {
    let id: String // the hwnd, as the verbs name it
    /// The visible frame, in guest desktop pixels, origin at the desktop's top left.
    var guestFrame: CGRect
    /// Windows' window rect (`outer=`): the visible frame with the invisible border around it that Windows resizes the
    /// window from; the visible frame when the row has none.
    var outerFrame: CGRect
    var title: String
    /// Not on screen on the Mac (miniaturized, so its Dock tile restores it).
    var minimized: Bool
    /// Windows' foreground window (`fg=1`): the Mac makes it the key window while BridgeVM is active.
    var foreground: Bool
    /// The top-level window an owned window or popup belongs to (`own=`): its Mac window is a child of that one's.
    var owner: String?
    /// A popup (`pop=1`: a menu, a drop-down list; without `owner`, a shell flyout such as Start): its Mac window never
    /// becomes key, the keyboard stays with the key window.
    var popup: Bool
    /// The Windows taskbar (`bar=1`, a popup without `owner`), shown when the user asks: no flyout the notice panel
    /// waits for, and no open app.
    var taskbar: Bool
    /// A restored window Windows lets the user resize (`resize=1`): Window › Move & Resize, Fill and other Mac tiling
    /// resize its Mac window too, and the new size goes to Windows (WINBOUNDS). Others only move on the Mac.
    var resizable: Bool
    /// The Windows display its frames are in the pixels of (`on`).
    var display = HvfGuestDisplay.first
    /// Start, Search, Quick Settings or the notification center, open: Windows closes it once another window has the
    /// keys. By its process: another popup that has them (a system dialog) must stay.
    var openFlyout = false
    private static let flyoutHosts: Set<String> = ["startmenuexperiencehost.exe", "searchhost.exe",
                                                   "shellexperiencehost.exe", "shellhost.exe"]

    init(id: String, guestFrame: CGRect, title: String, minimized: Bool = false, foreground: Bool = false,
         owner: String? = nil, popup: Bool = false, outerFrame: CGRect? = nil, taskbar: Bool = false,
         resizable: Bool = false) {
        self.id = id
        self.guestFrame = guestFrame
        self.outerFrame = outerFrame ?? guestFrame
        self.title = title
        self.minimized = minimized
        self.foreground = foreground
        self.owner = owner
        self.popup = popup
        self.taskbar = taskbar
        self.resizable = resizable
    }

    /// As the second display, at `second` on Windows' desktop, has it, if more of it is there than on the first, of
    /// `size`: its frames in that display's own pixels.
    func on(second: CGRect, first size: CGSize) -> HvfAppWindow {
        func area(_ display: CGRect) -> CGFloat { let part = guestFrame.intersection(display); return part.width * part.height }
        guard !minimized, area(second) > area(CGRect(origin: .zero, size: size)) else { return self }
        var window = self
        window.guestFrame = guestFrame.offsetBy(dx: -second.minX, dy: -second.minY)
        window.outerFrame = outerFrame.offsetBy(dx: -second.minX, dy: -second.minY)
        window.display = .second
        return window
    }

    /// The list's `min=1`; an older agent's minimized window is parked at -32000,-32000.
    init(_ record: GuestWindowRecord) {
        self.init(id: record.id, guestFrame: CGRect(x: record.x, y: record.y, width: record.width, height: record.height),
                  title: record.title, minimized: record.isMinimized || (record.x <= -32000 && record.y <= -32000),
                  foreground: record.isForeground, owner: record.owner, popup: record.isPopup, outerFrame: record.outer,
                  taskbar: record.isTaskbar, resizable: record.isResizable)
        openFlyout = popup && owner == nil && foreground && Self.flyoutHosts.contains(record.exe?.lowercased() ?? "")
    }
}

enum HvfAppWindowsChange: Equatable {
    case open(HvfAppWindow)
    case update(HvfAppWindow)
    case close(id: String)
}

/// The guest desktop laid over one Mac screen's visibleFrame (below the menu bar, beside the Dock): its points, or
/// with Retina resolution its backing pixels, as the display window's own requests are (HvfDisplayResizeRequest).
/// A visibleFrame past the guest's largest mode is asked for at the largest size of its aspect within that mode.
struct HvfAppWindowsDesktop: Equatable {
    /// Mac screen points, AppKit's bottom-left origin.
    let visibleFrame: CGRect
    let backingScale: CGFloat
    /// The view size the guest desktop is asked for, in points: the visibleFrame's, made smaller past the largest mode.
    let points: CGSize
    /// The guest desktop size the resize request asks for, in guest pixels.
    let pixels: CGSize

    init(visibleFrame: CGRect, backingScale: CGFloat, retina: Bool?) {
        self.visibleFrame = visibleFrame
        self.backingScale = backingScale
        let largest = HvfDisplayResizeRequest.maximum
        let fit = min(1, CGFloat(largest.width) / visibleFrame.width, CGFloat(largest.height) / visibleFrame.height)
        points = CGSize(width: visibleFrame.width * fit, height: visibleFrame.height * fit)
        let size = HvfDisplayResizeRequest.size(for: .init(points: points, scale: backingScale), retina: retina)
        pixels = size.map { CGSize(width: $0.width, height: $0.height) } ?? points
    }

    /// The part of the guest desktop a window's Mac window shows, in guest pixels: its outer frame, so the pointer
    /// reaches Windows' resize border, cut to the desktop (a maximized window's reaches past every edge), but never
    /// less than the visible frame, which a window dragged partly off the desktop still shows whole.
    func crop(for window: HvfAppWindow) -> CGRect {
        window.outerFrame.intersection(CGRect(origin: .zero, size: pixels)).union(window.guestFrame)
    }

    /// Where a guest rect is on the Mac, in screen points: y flips, from the visibleFrame's top left. x and y scale
    /// alike, as an app window's view fits its crop (HvfDisplayFit), so every point of its Mac window is in the crop.
    func macFrame(for guest: CGRect) -> CGRect {
        let scale = min(visibleFrame.width / pixels.width, visibleFrame.height / pixels.height)
        return CGRect(x: visibleFrame.minX + guest.minX * scale, y: visibleFrame.maxY - guest.maxY * scale,
                      width: guest.width * scale, height: guest.height * scale)
    }

    /// The guest pixel at a point of the Mac's screen, or the nearest one.
    func pixel(at point: CGPoint) -> CGPoint {
        let scale = min(visibleFrame.width / pixels.width, visibleFrame.height / pixels.height)
        return CGPoint(x: min(max((point.x - visibleFrame.minX) / scale, 0), pixels.width),
                       y: min(max((visibleFrame.maxY - point.y) / scale, 0), pixels.height))
    }

    /// The visible frame of a window the Mac moved here, to `mac`, from another display's desktop: its size in guest
    /// pixels stays, and Windows scales it if this display has another scale.
    func guestFrame(arriving window: HvfAppWindow, from source: Self, macFrame mac: CGRect) -> CGRect {
        // The Mac moves the whole crop, but WINBOUNDS positions only its visible part.
        let crop = source.macFrame(for: source.crop(for: window)), visible = source.macFrame(for: window.guestFrame)
        let at = pixel(at: CGPoint(x: mac.minX + (visible.minX - crop.minX), y: mac.maxY + (visible.maxY - crop.maxY)))
        let size = window.guestFrame.size
        return CGRect(x: min(at.x.rounded(), max(0, pixels.width - size.width)),
                      y: min(at.y.rounded(), max(0, pixels.height - size.height)), width: size.width, height: size.height)
    }

    /// The visible frame, in whole guest pixels, that puts `window`'s Mac window at `mac` (screen points), moved or
    /// resized by the Mac: the change from where macFrame(for:) puts its crop, applied to the visible frame. A size
    /// within a point of the crop's is AppKit's rounding, not a resize: the size stays (rounding it grew the window at
    /// a scale that is not whole). The window stays on this desktop (moved to another display, it comes back).
    func guestFrame(for window: HvfAppWindow, macFrame mac: CGRect) -> CGRect {
        let scale = min(visibleFrame.width / pixels.width, visibleFrame.height / pixels.height)
        let placed = macFrame(for: crop(for: window)), visible = window.guestFrame
        func size(_ mac: CGFloat, _ placed: CGFloat, _ guest: CGFloat) -> CGFloat {
            abs(mac - placed) <= 1 ? guest : max(1, (guest + (mac - placed) / scale).rounded())
        }
        let width = size(mac.width, placed.width, visible.width), height = size(mac.height, placed.height, visible.height)
        let x = (visible.minX + (mac.minX - placed.minX) / scale).rounded()
        let y = (visible.minY + (placed.maxY - mac.maxY) / scale).rounded()
        return CGRect(x: min(max(x, 0), max(0, pixels.width - width)), y: min(max(y, 0), max(0, pixels.height - height)),
                      width: width, height: height)
    }
}
