import CoreGraphics
import Foundation
import BridgeVMWindowProtocol

/// App Windows: each Windows app window is a Mac window of its own and the Windows taskbar is hidden.
/// The words and guest verbs live here; HvfAppWindowsController runs the mode.
enum HvfAppWindows {
    /// The mode's name everywhere it is shown; the operator chooses the final one.
    static let displayName = "App Windows"
    static func menuTitle(on: Bool) -> String { (on ? "Leave " : "Enter ") + displayName }

    static let shellBarHide = "SHELLBAR hide"
    static let shellBarShow = "SHELLBAR show"
    static let watchOn = "WINWATCH on"
    static let watchOff = "WINWATCH off"

    static let listFailedNotice = "\(displayName) ended because BridgeVM couldn’t get the window list from Windows."
    static let restartedNotice = "\(displayName) ended because Guest Tools restarted in Windows."
    static let notEnteredNotice = "BridgeVM couldn’t switch to \(displayName). Try again after Windows finishes starting."

    /// The agent's pushed notice that a window opened, closed, moved or changed. The relay prints guest notices
    /// with its `BVAGENT ` prefix (as `BVAGENT OPENURL …`); later fields are allowed.
    static func isChangedNotice(_ raw: String) -> Bool {
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        return line == "BVAGENT WINCHANGED" || line.hasPrefix("BVAGENT WINCHANGED ")
    }

    /// A new guest agent: the old one's taskbar and watch state is gone (as HvfWindowInventoryRequest reads it).
    static func agentRestarted(_ line: String) -> Bool {
        line.hasPrefix("BVAGENT READY ") || line.hasPrefix("BVAGENT re-READY ") || line.hasPrefix("BVAGENT SERVICE start")
    }

    /// The guest verb for what the user did to a Mac window. A miniaturize or restore the Mac window made to follow
    /// the guest (its last listed state already says so) sends nothing.
    static func verb(for action: HvfAppWindowAction, on window: HvfAppWindow) -> String? {
        switch action {
        case .becameKey: return "WINFOCUS \(window.id)"
        case .close: return "WINCLOSE \(window.id)"
        case .miniaturize: return window.minimized ? nil : "WINMIN \(window.id)"
        case .deminiaturize: return window.minimized ? "WINRESTORE \(window.id)" : nil
        }
    }

    /// What the Mac windows do to follow a new list: close the gone, then open the new and update the moved,
    /// renamed, minimized or restored from back to front (the list is front first), so the front one ends on top.
    static func changes(from old: [HvfAppWindow], to new: [HvfAppWindow]) -> [HvfAppWindowsChange] {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let listed = Set(new.map(\.id))
        var changes: [HvfAppWindowsChange] = old.filter { !listed.contains($0.id) }.map { .close(id: $0.id) }
        for window in new.reversed() {
            guard let previous = before[window.id] else { changes.append(.open(window)); continue }
            if previous != window { changes.append(.update(window)) }
        }
        return changes
    }
}

/// One guest app window as App Windows shows it.
struct HvfAppWindow: Equatable {
    let id: String // the hwnd, as the verbs name it
    /// Guest desktop pixels, origin at the desktop's top left.
    var guestFrame: CGRect
    var title: String
    /// Not on screen on the Mac (miniaturized, so its Dock tile restores it).
    var minimized: Bool
    /// Windows' foreground window (`fg=1`): the Mac makes it the key window while BridgeVM is active.
    var foreground: Bool

    init(id: String, guestFrame: CGRect, title: String, minimized: Bool = false, foreground: Bool = false) {
        self.id = id
        self.guestFrame = guestFrame
        self.title = title
        self.minimized = minimized
        self.foreground = foreground
    }

    /// The list's `min=1`; an older agent's minimized window is parked at -32000,-32000.
    init(_ record: GuestWindowRecord) {
        self.init(id: record.id, guestFrame: CGRect(x: record.x, y: record.y, width: record.width, height: record.height),
                  title: record.title, minimized: record.isMinimized || (record.x <= -32000 && record.y <= -32000),
                  foreground: record.isForeground)
    }
}

enum HvfAppWindowsChange: Equatable {
    case open(HvfAppWindow)
    case update(HvfAppWindow)
    case close(id: String)
}

/// The guest desktop laid over one Mac screen's visibleFrame (below the menu bar, beside the Dock): its points, or
/// with Retina resolution its backing pixels, as the display window's own requests are (HvfDisplayResizeRequest).
struct HvfAppWindowsDesktop: Equatable {
    /// Mac screen points, AppKit's bottom-left origin.
    let visibleFrame: CGRect
    let backingScale: CGFloat
    /// The guest desktop size the resize request asks for, in guest pixels.
    let pixels: CGSize

    init(visibleFrame: CGRect, backingScale: CGFloat, retina: Bool?) {
        self.visibleFrame = visibleFrame
        self.backingScale = backingScale
        let size = HvfDisplayResizeRequest.size(for: .init(points: visibleFrame.size, scale: backingScale), retina: retina)
        pixels = size.map { CGSize(width: $0.width, height: $0.height) } ?? visibleFrame.size
    }

    /// Where a guest rect is on the Mac, in screen points: y flips, and a desktop the guest's mode limits clamped
    /// is stretched over the whole visibleFrame.
    func macFrame(for guest: CGRect) -> CGRect {
        let sx = visibleFrame.width / pixels.width, sy = visibleFrame.height / pixels.height
        return CGRect(x: visibleFrame.minX + guest.minX * sx, y: visibleFrame.maxY - guest.maxY * sy,
                      width: guest.width * sx, height: guest.height * sy)
    }
}
