import ApplicationServices
import Foundation

/// Presses a control once it is enabled. Only `cannotComplete`, a refusal while another app is in front,
/// is pressed again, after the product is brought forward.
enum T17PressAction {
    static func perform(identifier: String, timeout: TimeInterval, enabled: () throws -> Bool?,
                        press: () -> AXError, activate: () -> Bool, now: () -> Date = Date.init,
                        pause: () -> Void = { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }) throws {
        let deadline = now().addingTimeInterval(timeout)
        var status: AXError?
        repeat {
            if try enabled() == true {
                status = press()
                if status == .success { return }
                guard status == .cannotComplete, activate() else { break }
            }
            pause()
        } while now() < deadline
        throw T17Blocker(code: "ui-element-missing", detail: status.map { "AXPress failed: \(identifier); ax_error=\($0.rawValue)" }
            ?? "identified UI element remained disabled: \(identifier); timeout_s=\(timeout)")
    }
}
