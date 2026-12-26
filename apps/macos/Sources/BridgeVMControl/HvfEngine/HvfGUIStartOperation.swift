import Foundation

/// GUI admission binds the accepted editor values, not a CLI saved-config digest.
@MainActor
final class HvfGUIStartOperation {
    let id = UUID()
    let configuration: HvfEngineConfig
    let effectAdmission = HvfRuntimeEffectAdmission()
    private(set) var workerPending = true
    private(set) var outcome: HvfRuntimeStartOutcome?
    private(set) var invalidationReason: String?

    // Capture this before the worker can launch. The checkpoint can disappear temporarily during commit.
    var awaitingResume: Bool

    init(configuration: HvfEngineConfig) {
        self.configuration = configuration
        awaitingResume = configuration.libraryContext.map { HvfSuspend.isSuspended(bundlePath: $0.config.bundlePath) } ?? false
    }

    func invalidate(_ reason: String = "The saved VM changed before startup. Review its settings and start Windows again.") {
        guard workerPending else { return }
        if invalidationReason == nil { invalidationReason = reason }
        effectAdmission.invalidate()
    }

    func finish(_ outcome: HvfRuntimeStartOutcome) {
        self.outcome = outcome
        workerPending = false
        effectAdmission.invalidate()
    }
}

@MainActor
enum HvfGUIStartAdmission {
    case accepted(HvfGUIStartOperation)
    case refused(String)
}
