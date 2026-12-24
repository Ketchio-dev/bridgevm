import AppKit
import ApplicationServices

/// Brings the launched product app to the front before driving it, and again before a press or key that needs it.
enum T17Activation {
    static func bringToFront(pid: pid_t, timeout: TimeInterval = 5) -> Bool {
        let app = AXUIElementCreateApplication(pid), running = NSRunningApplication(processIdentifier: pid)
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if running?.isActive == true { return true }
            // .activateIgnoringOtherApps is deprecated (documented as no effect since macOS 14); it stays until a
            // live T17 run shows that dropping it does not change activation.
            _ = running?.activate(options: [.activateIgnoringOtherApps])
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            if (try? T17AX.attribute(app, kAXFrontmostAttribute)) as? Bool == true { return true }
        } while Date() < deadline
        return running?.isActive == true
    }
}
