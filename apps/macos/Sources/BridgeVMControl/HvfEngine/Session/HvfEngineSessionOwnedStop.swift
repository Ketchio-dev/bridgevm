import Foundation

extension HvfEngineSession {
    /// Waits for Windows, however long it takes; only a Force Stop ends the VM before that.
    func requestOwnedStop(target: HvfOwnedRuntimeIdentity, operationID: UUID) -> HvfOwnedStopAdmission {
        guard let ownedController else { return .refused(.supervisionUnavailable) }
        resumeBeforeStop() // a paused Windows cannot shut down
        let result = ownedController.requestStop(target: target, operationID: operationID,
            pressPowerButton: { [weak self] in self?.pressGuestPowerButton() ?? false })
        if case .refused = result { return result }
        cancelOrderedInputTarget()
        ownedRuntimeChanged(token: ownedController.identity.token)
        return result
    }

    /// Stop's "Shut Down Again" once Windows outlasted the grace (HvfOwnedRunController.askGuestAgain).
    @discardableResult
    func askWindowsToShutDownAgain() -> Bool {
        guard let controller = ownedController, ownedProcessIdentity == controller.identity else { return false }
        resumeBeforeStop() // a paused Windows cannot shut down
        let asked = controller.askGuestAgain(pressPowerButton: { [weak self] in
            guard let self else { return false }
            return askLinuxAgentToShutDown() || pressGuestPowerButton()
        })
        ownedRuntimeChanged(token: controller.identity.token)
        return asked
    }

    /// A `bridgevm app stop` for a Stop under way: forces it, or asks Windows again once it outlasted the grace.
    func continueStop(force: Bool) {
        if force {
            if let target = ownedController?.forceStopTarget { _ = requestForceStop(target) }
        } else { askWindowsToShutDownAgain() }
    }

    func requestForceStop(_ target: HvfForceStopTarget) -> HvfForceStopResult {
        defer { refreshForceStopTarget() }
        guard ownedProcessIdentity == target.identity, let controller = ownedController,
              controller.identity == target.identity else { return .refused(.targetChanged) }
        guard !runtimeStartupWorkerPending else { return .refused(.notWaiting) }
        resumeBeforeStop() // the helper then saves the disk and UEFI variables as it stops
        let result = controller.requestForceStop(target)
        ownedRuntimeChanged(token: target.identity.token)
        return result
    }

    func refreshForceStopTarget() {
        let target: HvfForceStopTarget?, wait: HvfGuestStopWait?
        if !runtimeStartupWorkerPending,
           let controller = ownedController, ownedProcessIdentity == controller.identity {
            target = controller.forceStopTarget
            wait = controller.guestStopWait
        } else { target = nil; wait = nil }
        if forceStopTarget != target { forceStopTarget = target }
        if stopWait != wait { stopWait = wait }
    }
}
