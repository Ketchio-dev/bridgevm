import CoreGraphics
import Foundation

/// The display drops a click that arrives before its first guest frame, so the
/// click waits until the surface reports a presented frame in the focused window.
enum T17DisplayClick {
    static let surface = "bridgevm.runtime.display.surface"

    struct Target: Equatable {
        let value: String?
        let focused: Bool
        let frame: CGRect?
    }

    /// The display letterboxes the guest image, so a spot on the guest screen maps through the aspect-fitted
    /// image, whose size is the surface's accessibility value, `<width> by <height> pixels`.
    static func point(for target: Target, at spot: CGPoint = CGPoint(x: 0.5, y: 0.5)) -> CGPoint? {
        let parts = (target.value ?? "").replacingOccurrences(of: " pixels", with: "").components(separatedBy: " by ").compactMap(Int.init)
        guard target.focused, let frame = target.frame, frame.width > 0, frame.height > 0,
              parts.count == 2, parts[0] > 0, parts[1] > 0 else { return nil }
        let scale = min(frame.width / CGFloat(parts[0]), frame.height / CGFloat(parts[1]))
        return CGPoint(x: frame.midX + (spot.x - 0.5) * CGFloat(parts[0]) * scale,
                       y: frame.midY + (spot.y - 0.5) * CGFloat(parts[1]) * scale)
    }

    static func click(at spot: CGPoint, timeout: TimeInterval, read: () -> Target?, post: (CGPoint) -> Bool,
                      now: () -> Date = Date.init,
                      pause: () -> Void = { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) },
                      coveredBy: (CGPoint) -> String? = { _ in nil }) throws {
        let deadline = now().addingTimeInterval(timeout)
        var cover: String?
        while now() < deadline {
            if let point = read().flatMap({ self.point(for: $0, at: spot) }) {
                // The click is a system-wide event: withhold it while another app's
                // window (for example the operator's own VM) is on top at that point.
                cover = coveredBy(point)
                if cover == nil, now() < deadline {
                    guard post(point) else {
                        throw T17Blocker(code: "ui-element-missing", detail: "display click events could not be created")
                    }
                    return
                }
            }
            pause()
        }
        if let cover {
            throw T17Blocker(code: "display-covered", detail: "another app's window (\(cover)) covers the guest display; click withheld")
        }
        throw T17Blocker(code: "ui-element-missing", detail: "guest display surface did not present a frame in the focused window")
    }

    /// The owner of the topmost visible on-screen window under a global point
    /// when that owner is not `pid`; nil when `pid` owns it or nothing is there.
    /// Window bounds and owners need no screen-recording permission.
    static func otherOwner(at point: CGPoint, pid: pid_t) -> String? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }
        return topOwner(at: point, pid: pid, windows: windows)
    }

    static func topOwner(at point: CGPoint, pid: pid_t, windows: [[String: Any]]) -> String? {
        for window in windows {   // front to back
            // The Dock (layer 20), Notification Center (21) and the menu bar (24) keep full-screen
            // windows above every app on macOS 27; they do not cover it. Floating panels below them
            // do, such as a Passwords helper panel at layer 3.
            guard (window[kCGWindowLayer as String] as? Int ?? 0) < 20,
                  let bounds = (window[kCGWindowBounds as String] as? NSDictionary).flatMap({
                CGRect(dictionaryRepresentation: $0)
            }), bounds.contains(point), (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            let owner = (window[kCGWindowOwnerPID as String] as? Int).map { pid_t($0) }
            return owner == pid ? nil : (window[kCGWindowOwnerName as String] as? String ?? "pid \(owner ?? -1)")
        }
        return nil
    }

    static func post(_ point: CGPoint) -> Bool {
        let events = [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp].compactMap {
            CGEvent(mouseEventSource: nil, mouseType: $0, mouseCursorPosition: point, mouseButton: .left)
        }
        guard events.count == 3 else { return false }
        events.forEach { $0.post(tap: .cghidEventTap) }
        return true
    }
}
