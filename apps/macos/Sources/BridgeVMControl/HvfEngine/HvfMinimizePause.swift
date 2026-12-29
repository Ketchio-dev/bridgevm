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

/// One timer for the entire stretch out of view. A manual Resume while the
/// window is hidden leaves the VM running until the next time it disappears.
@MainActor
final class HvfCoveredPause {
    static let preferenceKey = "pauseWhenCovered"
    private let delay: Duration
    private var pause = HvfMinimizePause()
    private(set) var waiting: Task<Void, Never>?

    init(delay: Duration = .seconds(300)) { self.delay = delay }
    deinit { waiting?.cancel() }

    func update(_ session: HvfEngineSession, covered: Bool, enabled: Bool) {
        guard covered, enabled else {
            waiting?.cancel()
            waiting = nil
            pause.restore(session)
            return
        }
        guard waiting == nil, session.pause == .running, session.appWindows == nil,
              session.appWindowsPending == nil, !session.config.usesSecondDisplay else { return }
        let boot = session.guestBoot, generation = session.displayPauseGeneration
        waiting = Task { [weak self, weak session, delay] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, let session, session.guestBoot == boot, generation == session.displayPauseGeneration,
                  case .connected = session.connectionState else { return }
            pause.minimize(session, enabled: true)
        }
    }
}
