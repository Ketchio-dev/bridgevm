import Foundation

extension HvfEngineSession {
    /// Only an installation on the persistent disk should hide the drive on future starts.
    var agentSeenMarker: URL { URL(fileURLWithPath: config.evidenceDir).appendingPathComponent(VMLibrary.agentSeenMarkerName) }

    var guestToolsSeen: Bool {
        guestToolsSeenOnDiscardableDisk || FileManager.default.fileExists(atPath: agentSeenMarker.path)
    }

    /// From poll(): the agent notice for this moment (HvfAgentSilenceNotice).
    func refreshAgentSilence() {
        agentSilenceNotice.refresh(now: ownedStartNow(), running: agentSilenceWatched, serviceStarted: serviceStarted,
            firstConnection: { firstConnectionNotice }) {
            guestToolsSeen
        }
        ownedController?.guestAgentSilence(agentSilenceNotice.agentOverdue, pressPowerButton: pressGuestPowerButton)
        if guestToolsMissing { fileDrops.guestToolsMissing() }
    }

    /// No agent will come by itself to take dropped files. Not `.missingToolsAfterInstall`: Windows may still be at
    /// its setup pages then, and the first sign-in installs the agent, which takes them. READY (`.connected`) comes
    /// before the SERVICE start that clears the notice.
    var guestToolsMissing: Bool { agentSilenceNotice.shown == .missingTools && connectionState == .booting }

    private var firstConnectionNotice: HvfAgentSilenceNotice.Kind? {
        guard let vm = config.libraryContext?.config, vm.installPending != true else { return nil }
        let bundle = URL(fileURLWithPath: vm.bundlePath)
        let committed = bundle.appendingPathComponent(HvfWindowsInstallRequest.doneFileName)
        if FileManager.default.fileExists(atPath: committed.path) {
            return .awaitingFirstConnection
        }
        let pending = bundle.appendingPathComponent(HvfWindowsInstallRequest.fileName)
        return FileManager.default.fileExists(atPath: pending.path) ? nil : .missingTools
    }

    func noteAgentServiceStarted() {
        guestToolsServiceStarts += 1
        guestToolsMessage = nil
        if config.rollback {
            guestToolsSeenOnDiscardableDisk = true
            // A late connection cancels a pending repair, but never promotes a new temporary install.
            guard guestToolsRepairRemovedMarker else { return }
            guestToolsRepairRemovedMarker = false
        }
        let path = agentSeenMarker.path
        if !FileManager.default.fileExists(atPath: path) { _ = FileManager.default.createFile(atPath: path, contents: nil) }
    }

    /// Paused, stopping, or restarting (Windows goes down on purpose): quiet, and the wait for the
    /// agent starts again when the VM runs on. Also quiet when Windows can't start from the disk
    /// (HvfBootFailureNotice): no agent will come, and restarting Windows doesn't help.
    private var agentSilenceWatched: Bool {
        guard !isLinuxGuest, pause == .running, restartRequest == nil, !guiStartCleanupOnly,
              bootFailureNotice.text == nil else { return false }
        switch connectionState {
        case .booting, .connected: return true
        case .stopped, .stopping, .timedOut: return false
        }
    }
}
