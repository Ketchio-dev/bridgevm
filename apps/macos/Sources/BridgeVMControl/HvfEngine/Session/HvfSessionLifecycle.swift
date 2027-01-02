import Foundation

extension HvfEngineSession {
    @discardableResult
    func acceptStartConfiguration(_ config: HvfEngineConfig) -> Bool {
        guard !hasActiveRuntimeWork, !workAdmissionGate.isChecking else { return false }
        guard workAdmissionGate.check(workAdmission, reportRefusal: true) == nil else { return false }
        self.config = config
        return true
    }

    @discardableResult
    func attachIfStopped() -> Bool {
        guard !hasActiveRuntimeWork, !workAdmissionGate.isChecking else { return false }
        return attachToRunningVM(reportRefusal: false)
    }

    @discardableResult
    func attachToRunningVM(reportRefusal: Bool = true) -> Bool {
        guard !runtimeTransitionInProgress, !hasPendingRuntimeStart, !hasPendingRuntimeMutation, !mayHaveOwnedWork else { return false }
        guard workAdmissionGate.check(workAdmission, reportRefusal: reportRefusal) == nil else { return false }
        guard processIsRunning(config.targetDiskPath) else { return false }
        runtimeTransitionInProgress = true
        defer { runtimeTransitionInProgress = false }
        adoptObservedAttachment()
        return true
    }

    /// Caller has already checked the external runtime and holds a transition or start reservation.
    func adoptObservedAttachment() {
        timer?.invalidate(); timer = nil
        process = nil; ownedController = nil
        closeLiveInput()
        attachedToExistingProcess = true
        nextAttachedLivenessCheck = HvfAttachedLivenessSchedule.next(after: Date())
        resetObservedRuntimeState(clearEvents: true)
        connectionState = .booting
        beginRunLogBacklog()
        startPolling() // reads run.log from the start, and resumes a paused VM once it is read
    }

    func ownedRuntimeChanged(token: UUID) { // runs on every controller tick: assign only a changed state
        defer { updateSleepPrevention() }
        guard let controller = ownedController, controller.identity.token == token else { return }
        if camera.active, camera.helper != cameraHelper { camera.disconnect() }
        lastOwnedExit = controller.runnerExit
        if controller.teardownConfirmed {
            markStopped()
            controller.typedInput.forget() // the runner and its helper are gone
        }
        else if controller.failure != nil {
            if connectionState != .timedOut { connectionState = .timedOut }
        }
        else if controller.operation != nil { if connectionState != .stopping { connectionState = .stopping } }
        refreshForceStopTarget()
    }

    @discardableResult
    func stopOwned(expectedToken: UUID) -> HvfRuntimeStopOutcome {
        if ownedProcessIdentity == nil, lastOwnedExit?.identity.token == expectedToken { return .alreadyStopped }
        guard let controller = ownedController, ownedProcessIdentity?.token == expectedToken,
              !runtimeStartupWorkerPending else { return .notOwned }
        let existing = controller.operation != nil
        _ = requestOwnedStop(target: controller.identity, operationID: UUID())
        return existing ? .alreadyStopping : .requested
    }
}

extension HvfEngineSession: ControlAppTerminationSession {
    /// The app's exit closes an owned runner's input, which cancels it; a pending start may still spawn one.
    /// A runner that already died has nothing left to cancel or confirm, so waiting for it only held
    /// Quit for two deadlines behind a shutdown question and a Force Stop that had no target.
    var blocksAppTermination: Bool { (mayHaveOwnedWork && !runnerDiedWithoutCleanup) || hasPendingRuntimeStart }
    /// Not once the runner failed to finish: its save is no longer worth waiting for.
    var isSuspending: Bool { pause == .suspending && connectionState != .timedOut }
    var terminationName: String? { displayTitle }
    var discardsChangesAtShutdown: Bool { config.libraryContext != nil && config.rollback }

    var canSuspendForQuit: Bool {
        terminationStopAvailable && suspendAvailable && restartRequest == nil
    }

    func warnBeforeTerminationSuspend() -> Bool {
        guard let message = refusalOrWarningBeforeSuspend() else { return false }
        pauseNotice = message
        return true
    }

    func requestTerminationSuspend() -> Bool {
        guard let message = requestSuspend().message else { return true }
        pauseNotice = message
        return false
    }

    /// This app's own run, with no stop under way yet: the Shut Down below, and the Virtual Machine menu's, can begin.
    var terminationStopAvailable: Bool {
        guard let controller = ownedController, controller.operation == nil,
              let identity = ownedProcessIdentity else { return false }
        return identity == controller.identity
    }

    /// Also from each poll of a quit that waits: a Stop already under way whose Windows outlasted the grace
    /// (it cancelled its shutdown, say) is asked again, as Shut Down and Quit says it will.
    func requestTerminationStop() {
        if stopWait == .windowsStillRunning { askWindowsToShutDownAgain(); return }
        guard terminationStopAvailable, let identity = ownedProcessIdentity else { return }
        stopOwned(expectedToken: identity.token)
    }

    func requestTerminationForceStop() {
        guard let target = forceStopTarget else { return }
        _ = requestForceStop(target)
    }

    func pollTerminationWait() { poll() }
}
