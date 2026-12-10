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

    static let shellBarHide = "SHELLBAR hide"
    static let shellBarShow = "SHELLBAR show"
    static let watchOn = "WINWATCH on"
    static let watchOff = "WINWATCH off"

    static let listFailedNotice = "\(displayName) ended because BridgeVM couldn’t get the window list from Windows."
    static let notEnteredNotice = "BridgeVM couldn’t switch to \(displayName). Try again after Windows finishes starting."
    /// With no Windows window open (Windows restarted, or its last app closed), App Windows shows nothing of the VM.
    static let emptyNotice = "No Windows app is open. Click BridgeVM in the Dock to open Start, or press "
        + "Control-Command-C to show the Windows desktop."
    /// The same while the VM is paused: the Dock opens no Start then, and the strip offers Resume.
    static let emptyPausedNotice = "Windows is paused, and no Windows app is open. Resume it, or press "
        + "Control-Command-C to show the Windows desktop."

    /// The agent's pushed notice that a window opened, closed, moved or changed. The relay prints guest notices
    /// with its `BVAGENT ` prefix (as `BVAGENT OPENURL …`); later fields are allowed.
    /// The agent's watch runs (WINWATCH on answered OK): it tells every change, so no fallback list is needed.
    static func watchStarted(_ raw: String) -> Bool {
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        return line == "BVAGENT \(watchOn) -> OK WINWATCH"
    }

    /// App Windows' own lines in run.log: the window lists, the watch's notices and the answers to its verbs, dozens a
    /// second while a window is dragged. They are not Guest Tools activity for the VM's feed while App Windows runs; an
    /// answer that failed (ERR) is, and so is every one out of App Windows (the diagnostics box sends these verbs too).
    static func isTraffic(_ raw: String) -> Bool {
        let line = raw.hasSuffix("\r") ? raw.dropLast() : Substring(raw)
        guard line.hasPrefix("BVAGENT ") else { return false }
        let tokens = line.split(separator: " ")
        return tokens.count > 1 && trafficVerbs.contains(String(tokens[1])) && !tokens.contains("ERR")
    }
    private static let trafficVerbs: Set = ["WINLIST", "WINCHANGED", "WINWATCH", "WINBOUNDS", "WINFOCUS", "WINCLOSE",
                                            "WINMIN", "WINRESTORE", "SHELLBAR"]

    /// The window Windows answered a WINBOUNDS for (`BVAGENT WINBOUNDS <hwnd> … -> OK WINBOUNDS`, or ERR): it took the
    /// frame or kept its own, and its move notice says where. Nil for any other line.
    static func boundsAnswered(_ raw: String) -> String? {
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        let prefix = "BVAGENT WINBOUNDS "
        guard line.hasPrefix(prefix), line.contains(" -> ") else { return nil }
        return HvfGuestWindowValidation.handle(String(line.dropFirst(prefix.count).prefix { $0 != " " }))
    }

    static func isChangedNotice(_ raw: String) -> Bool {
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        return line == "BVAGENT WINCHANGED" || line.hasPrefix("BVAGENT WINCHANGED ")
    }

    /// The windows a WINCHANGED says only moved or resized: `move=<hwnd>,<x>,<y>,<w>,<h>` each, in WINLIST rows'
    /// units, read by the agent just before it wrote the notice, with the window rect of its
    /// `outer=<hwnd>,<x>,<y>,<w>,<h>` (as WINLIST's `outer=`; the frame without one, or one that does not read).
    /// Empty for a plain WINCHANGED (anything else changed: the windows are listed again) and when a move token
    /// does not read; other tokens are ignored.
    static func moves(in raw: String) -> [(id: String, frame: CGRect, outer: CGRect)] {
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        var moves: [(id: String, frame: CGRect)] = []
        var outers: [String: Substring] = [:]
        for token in line.split(separator: " ").dropFirst(2) {
            if token.hasPrefix("outer=") {
                let value = token.dropFirst(6)
                if let comma = value.firstIndex(of: ","),
                   let id = HvfGuestWindowValidation.handle(String(value[..<comma])) {
                    outers[id] = value[value.index(after: comma)...]
                }
                continue
            }
            guard token.hasPrefix("move=") else { continue }
            let fields = token.dropFirst(5).split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 5, let id = HvfGuestWindowValidation.handle(fields[0]),
                  let x = Int(fields[1]), let y = Int(fields[2]), let width = Int(fields[3]), let height = Int(fields[4]),
                  HvfGuestWindowValidation.bounds(x: x, y: y, width: width, height: height) else { return [] }
            moves.append((id, CGRect(x: x, y: y, width: width, height: height)))
        }
        return moves.map { move in
            let outer = outers[move.id].flatMap { HvfGuestWindowValidation.outer($0, around: move.frame) }
            return (move.id, move.frame, outer ?? move.frame)
        }
    }

    /// A new guest agent: the old one's taskbar and watch state is gone (as HvfWindowInventoryRequest reads it).
    static func agentRestarted(_ line: String) -> Bool {
        line.hasPrefix("BVAGENT READY ") || line.hasPrefix("BVAGENT re-READY ") || line.hasPrefix("BVAGENT SERVICE start")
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
        case .moved: return nil // HvfAppWindowsController.act: it takes the desktop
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

    /// The list's `min=1`; an older agent's minimized window is parked at -32000,-32000.
    init(_ record: GuestWindowRecord) {
        self.init(id: record.id, guestFrame: CGRect(x: record.x, y: record.y, width: record.width, height: record.height),
                  title: record.title, minimized: record.isMinimized || (record.x <= -32000 && record.y <= -32000),
                  foreground: record.isForeground, owner: record.owner, popup: record.isPopup, outerFrame: record.outer,
                  taskbar: record.isTaskbar, resizable: record.isResizable)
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
