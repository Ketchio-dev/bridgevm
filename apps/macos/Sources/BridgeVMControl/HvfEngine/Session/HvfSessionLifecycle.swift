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
    func attachToRunningVM(reportRefusal: Bool = true, reportDuplicateLaunch: Bool = false) -> Bool {
        guard !runtimeTransitionInProgress, !hasPendingRuntimeStart, !hasPendingRuntimeMutation, !mayHaveOwnedWork else { return false }
        guard workAdmissionGate.check(workAdmission, reportRefusal: reportRefusal) == nil else { return false }
        guard process?.isRunning != true else { return false }
        guard processIsRunning(config.targetDiskPath) else { return false }
        if process != nil { markStopped() }
        runtimeTransitionInProgress = true
        defer { runtimeTransitionInProgress = false }
        adoptObservedAttachment(reportDuplicateLaunch: reportDuplicateLaunch)
        return true
    }

    /// Caller has already checked the external runtime and holds a transition or start reservation.
    func adoptObservedAttachment(reportDuplicateLaunch: Bool) {
        timer?.invalidate(); timer = nil
        process = nil; ownedController = nil
        closeLiveInput()
        attachedToExistingProcess = true
        nextAttachedLivenessCheck = HvfAttachedLivenessSchedule.next(after: Date())
        resetObservedRuntimeState(clearEvents: true)
        connectionState = .booting
        beginRunLogBacklog()
        startPolling() // reads run.log from the start, and resumes a paused VM once it is read
        if reportDuplicateLaunch {
            append(.unknown("attached to the already running HVF engine; duplicate launch prevented"))
        }
    }

    func ownedRuntimeChanged(token: UUID) { // runs on every controller tick: assign only a changed state
        defer { updateSleepPrevention() }
        guard let controller = ownedController, controller.identity.token == token else { return }
        lastOwnedExit = controller.runnerExit
        if controller.teardownConfirmed {
            markStopped()
            controller.typedInput.forget() // the runner and its helper are gone
        }
        else if controller.failure != nil, !(controller.supervisionLost && controller.operation == nil && controller.process.isRunning) {
            if connectionState != .timedOut { connectionState = .timedOut }
        }
        else if controller.operation != nil { if connectionState != .stopping { connectionState = .stopping } }
        refreshForceStopTarget()
    }

    @discardableResult
    func stopOwned(expectedToken: UUID) -> HvfRuntimeStopOutcome {
        if ownedProcessIdentity == nil, lastOwnedExit?.identity.token == expectedToken { return .alreadyStopped }
        guard ownedProcessIdentity?.token == expectedToken, process != nil else { return .notOwned }
        return requestStop()
    }

    private func requestStop() -> HvfRuntimeStopOutcome {
        guard !runtimeStartupWorkerPending else { return .notOwned }
        if let controller = ownedController {
            let existing = controller.operation != nil
            _ = requestOwnedStop(target: controller.identity, operationID: UUID(), afterGrace: .offerForceStop)
            return existing ? .alreadyStopping(deadline: nil) : .requested(deadline: nil)
        }
        if connectionState == .stopping { return .alreadyStopping(deadline: stopDeadline) }
        let ownsRunningProcess = process?.isRunning == true
        let attachedProcessIsRunning = attachedToExistingProcess && processIsRunning(config.targetDiskPath)
        guard ownsRunningProcess || attachedProcessIsRunning else {
            markStopped()
            return .alreadyStopped
        }
        resumeBeforeStop()
        connectionState = .stopping
        cancelOrderedInputTarget()
        // Uptime, like the owned path: a Mac asleep during the shutdown must not use up the 180 s.
        stopDeadline = hostNow().addingTimeInterval(180)
        sendGracefulStopIfReady()
        if timer == nil { startPolling() }
        return .requested(deadline: stopDeadline)
    }

    /// Asks a connected guest to shut down once a stop is pending, or ends the wrapper when it cannot.
    /// A legacy wrapper launch has no Force Stop control, so its 180 s deadline still ends the wrapper.
    func sendGracefulStopIfReady() {
        guard case .stopping = connectionState, serviceStarted, !stopCommandSent else { return }
        stopCommandSent = true
        if sendCtl(HvfGuestStopCommand.shutdown.line) {
            append(.unknown("graceful guest shutdown requested"))
            return
        }
        append(.unknown("graceful guest shutdown unavailable; terminating the HVF wrapper"))
        if let process {
            process.terminate()
        } else if attachedToExistingProcess {
            Shell.killProcesses(matching: config.targetDiskPath)
        }
        stopDeadline = nil
    }

    func pollLegacyStop() {
        if ownedController == nil, case .stopping = connectionState {
            sendGracefulStopIfReady()
            if let stopDeadline, hostNow() >= stopDeadline {
                append(.unknown("graceful shutdown timed out; terminating the wrapper"))
                if let process {
                    process.terminate()
                } else if attachedToExistingProcess {
                    // pgrep, waited for: off the main actor, like the attached liveness lookup.
                    let disk = config.targetDiskPath
                    Task.detached { Shell.killProcesses(matching: disk) }
                }
                self.stopDeadline = nil
            }
        }
    }
}

extension HvfEngineSession: ControlAppTerminationSession {
    /// The app's exit closes an owned runner's input, which cancels it; a pending start may still spawn one.
    /// A runner that already died has nothing left to cancel or confirm, so waiting for it only held
    /// Quit for two deadlines behind a shutdown question and a Force Stop that had no target.
    var blocksAppTermination: Bool { (mayHaveOwnedWork && !runnerDiedWithoutCleanup) || hasPendingRuntimeStart }
    var terminationName: String? { displayTitle }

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
