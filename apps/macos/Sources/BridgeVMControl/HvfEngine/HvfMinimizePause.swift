import Foundation

/// Only the window that paused this run may resume it. A later manual pause and a full drive
/// both advance displayPauseGeneration, even when no display ticks happen in between.
@MainActor
struct HvfMinimizePause {
    static let preferenceKey = "pauseOnMinimize"
    private var requested: (boot: Int, generation: UInt64)?

    mutating func minimize(_ session: HvfEngineSession, enabled: Bool) {
        guard enabled, !ControlDisplayClose.quitting, session.ownedProcessIdentity != nil,
              session.pause == .running, session.diskFullPath == nil, session.restartRequest == nil,
              !session.preparingSnapshot, session.appWindows == nil, session.appWindowsPending == nil,
              !session.config.usesSecondDisplay, session.requestPause() == .requested else { return }
        requested = (session.guestBoot, session.displayPauseGeneration)
    }

    mutating func restore(_ session: HvfEngineSession) {
        defer { requested = nil }
        guard let requested, requested.boot == session.guestBoot,
              requested.generation == session.displayPauseGeneration, session.pause.showsResume,
              session.pauseNotice == nil, session.diskFullPath == nil, session.pauseAvailable else { return }
        if let message = session.requestResume().message { session.pauseNotice = message }
    }
}
