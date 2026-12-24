import Darwin
@testable import BridgeVMControl

/// Complements a live kqueue witness when cancellation wins before registration.
/// Call only with the exact retained runner's validated completion.
enum HvfOwnedRunnerReapedEvidence {
    static func confirmed(_ summary: HvfOwnedRuntimeRoleSummary, role: String,
                          witness: HvfOwnedRunnerExitWitness?) -> Bool {
        guard summary.spawnedCount == summary.reapedCount, summary.spawnedCount <= 1 else { return false }
        guard let child = summary.last else { return summary.spawnedCount == 0 && witness == nil }
        guard child.role == role, child.pid > 0 else { return false }
        if let witness { return witness.observe() }
        // Signal zero observes existence only. A live/reused PID or EPERM refuses.
        // ESRCH corroborates the supervisor's exact reaped PID without attaching
        // to, or terminating, any process after its identity could have expired.
        return Darwin.kill(child.pid, 0) == -1 && errno == ESRCH
    }
}
