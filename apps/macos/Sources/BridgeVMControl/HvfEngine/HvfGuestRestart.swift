import Foundation

/// What a Restart sent.
enum HvfRestartRequest: Equatable, Sendable {
    /// The guest agent ran `shutdown.exe /r /t 0`; Windows asks each app to close first. Linux got the power button.
    case windowsAsked
    /// `RESET` went to the VMM: the boot ends at once, as after a power cut.
    case reset

    func message(linux: Bool, discardChanges: Bool = false) -> String {
        switch self {
        case .windowsAsked where linux:
            return "Answer any prompt in Linux. To restart automatically, Linux must shut down within 3 minutes of the power button press."
                + (discardChanges ? " A later shutdown discards changes to the system disk." : "")
        case .windowsAsked:
            return "BridgeVM asked Windows to restart. Check the VM display for apps blocking the restart."
        case .reset:
            return "Resetting the VM."
        }
    }
}

/// A request and the guest boot it targets. The boot's reset record completes it; any boot change
/// clears it (HvfEngineSession.guestBootChanged), so Restart is always available again.
struct HvfPendingRestart: Equatable, Sendable {
    let kind: HvfRestartRequest
    let boot: Int
    let sentAt: TimeInterval
    /// The VMM took the `RESET` line (`BVPOWER host reset`); the reset record follows.
    var acknowledged = false
}

/// Why a Restart can only offer a Reset now.
enum HvfResetPrompt: Equatable, Sendable {
    /// No guest agent (login screen, early boot, an agent that stopped): Windows cannot be asked.
    case agentUnavailable
    /// Windows was asked and has not restarted (an app may be holding it); it can be asked again.
    case windowsHasNotRestarted
}

/// The open Reset confirmation and the guest boot it was asked for.
struct HvfResetConfirmation: Equatable, Sendable {
    let prompt: HvfResetPrompt
    let boot: Int
}

enum HvfRestartOutcome: Equatable, Sendable {
    case requested(HvfRestartRequest)
    /// Only a Reset is left; the user answers `resetConfirmation` with `requestReset()`.
    case needsResetConfirmation(HvfResetPrompt)
    case refused(String)

    /// What to show next to the control; nil while `restartRequest` already says it.
    var message: String? {
        if case let .refused(message) = self { return message }
        return nil
    }
}

extension HvfEngineSession {
    /// Windows asks each app to close, as the Start menu's restart does; no `/f`.
    static let guestRestartCommand = "shutdown.exe /r /t 0"
    /// Linux has no agent to ask: the power button, and the VMM starts the VM again once Linux has shut down.
    static let linuxRestartLine = "POWERBUTTON restart"
    /// The VMM ends the boot as a guest PSCI SYSTEM_RESET does (live_input.rs).
    static let resetLine = "RESET"
    /// The VMM's reply to a `RESET` line it took; the reset record follows.
    static let resetAcknowledgement = "BVPOWER host reset"
    /// A running helper takes `RESET` within milliseconds. A line written after a reset record but
    /// before the next helper opens input.ctl is never read (it starts at the end), so an
    /// unacknowledged Reset is dropped after this long and Restart works again.
    static let resetAcknowledgementTimeout: TimeInterval = 5

    /// Restart asks Windows through the guest agent, once per boot; otherwise only a Reset is left,
    /// after the user confirms it (`resetConfirmation`, answered by `requestReset()`).
    func requestRestart() -> HvfRestartOutcome {
        guard vmmControlAvailable else { return .refused(Self.restartUnavailable) }
        if let pending = restartRequest, pending.kind == .reset { return .requested(.reset) }
        let prompt: HvfResetPrompt
        if !serviceStarted, !isLinuxGuest {
            prompt = .agentUnavailable
        } else if restartRequest != nil {
            prompt = .windowsHasNotRestarted
        } else if askWindows() {
            return .requested(.windowsAsked)
        } else if isLinuxGuest {
            return .refused(Self.linuxNotAsked)
        } else {
            prompt = .agentUnavailable
        }
        resetConfirmation = HvfResetConfirmation(prompt: prompt, boot: guestBoot)
        return .needsResetConfirmation(prompt)
    }

    /// Unlike the window, a CLI request cannot answer a Reset dialog or resume a paused VM.
    func requestGracefulRestart() -> NativeRuntimeReply<Bool> {
        guard pauseAvailable, pause == .running, !guestAsleep, !driveDisconnected, !hasPendingRuntimeMutation,
              runtimeFailureText == nil else {
            return .init(reason: "Wait for the VM to be running and awake before requesting a restart.")
        }
        guard restartRequest == nil, resetConfirmation == nil else {
            return .init(reason: "A restart is already pending. Check the VM window for a prompt.")
        }
        guard askWindows() else { return .init(reason: isLinuxGuest ? Self.linuxNotAsked : Self.agentUnavailable) }
        return .init(observation: true)
    }

    /// The user asks Windows again from the confirmation.
    func requestWindowsRestart() -> HvfRestartOutcome {
        guard takeConfirmation() != nil else { return .refused(Self.bootChanged) }
        guard vmmControlAvailable else { return .refused(Self.restartUnavailable) }
        return askWindows() ? .requested(.windowsAsked)
            : .refused(isLinuxGuest ? Self.linuxNotAsked : Self.agentUnavailable)
    }

    /// The user confirmed the Reset offered for this boot: the VM restarts at once, and Windows loses
    /// what it has not saved.
    func requestReset() -> HvfRestartOutcome {
        guard takeConfirmation() != nil else { return .refused(Self.bootChanged) }
        guard vmmControlAvailable else { return .refused(Self.restartUnavailable) }
        if let pending = restartRequest, pending.kind == .reset { return .requested(.reset) }
        guard appendVMMControl(Self.resetLine) else {
            return .refused("Couldn’t send the reset request. Try again or shut down the VM.")
        }
        restartRequest = HvfPendingRestart(kind: .reset, boot: guestBoot, sentAt: ownedStartNow())
        append(.unknown("VM reset requested"))
        return .requested(.reset)
    }

    func cancelResetConfirmation() { resetConfirmation = nil }

    /// A guest reset record, or the run starting or ending: the next boot is a different one.
    func guestBootChanged() {
        camera.disconnect()
        // Close the gate before publishing the boot: App Windows leaves synchronously and must
        // not send commands to the previous guest. PONG can start a service without a fresh READY.
        serviceStarted = false
        linuxAgentReady = false
        if keepsGuestResolution { keepsGuestResolution = false }
        if resolutionNotice != nil { resolutionNotice = nil }
        savedResumeResources = nil
        if guestAsleep { guestAsleep = false }
        guestToolsID = nil
        guestStartApps = false
        guestOpenShare = false
        guestSecondDisplay = false
        guestShowsPointer = false
        abandonDragOuts()
        lastHeartbeatDate = nil
        lastHeartbeatAge = nil
        guestBoot += 1
        diskSyncNotice.reclaim = .idle
        if quickSnapshotNotice != nil { quickSnapshotNotice = nil }
        pauseEnded()
        agentSilenceNotice.reset()
        guestToolsMessage = nil
        if discNotice != nil { discNotice = nil }
        if restartRequest != nil { restartRequest = nil }
        if resetConfirmation != nil { resetConfirmation = nil }
        if restartNotice != nil { restartNotice = nil }
    }

    /// run.log said the VMM took a `RESET`.
    func resetAcknowledged() {
        guard var pending = restartRequest, pending.kind == .reset, pending.boot == guestBoot else { return }
        pending.acknowledged = true
        restartRequest = pending
    }

    /// From poll(): a Reset no helper took is dropped, so the user can press again.
    func expireUnacknowledgedReset() {
        guard let pending = restartRequest, pending.kind == .reset, !pending.acknowledged,
              ownedStartNow() - pending.sentAt >= Self.resetAcknowledgementTimeout else { return }
        restartRequest = nil
        restartNotice = "The VM didn’t acknowledge the reset request. Choose Restart again."
        append(.unknown("VM reset request not taken; Restart is available again"))
    }

    private func askWindows() -> Bool {
        guard serviceStarted || isLinuxGuest else { return false }
        resumeBeforeStop() // a paused Windows cannot restart
        guard isLinuxGuest ? writeLiveInput(Self.linuxRestartLine) : sendCtl(Self.guestRestartCommand) else { return false }
        restartRequest = HvfPendingRestart(kind: .windowsAsked, boot: guestBoot, sentAt: ownedStartNow())
        restartNotice = nil
        append(.unknown("guest restart requested"))
        return true
    }

    /// The open confirmation, if it was asked for this boot; it is used up either way.
    private func takeConfirmation() -> HvfResetConfirmation? {
        defer { resetConfirmation = nil }
        guard let confirmation = resetConfirmation, confirmation.boot == guestBoot else { return nil }
        return confirmation
    }

    private static let restartUnavailable = "Start the VM before requesting a restart."
    private static let agentUnavailable = "Couldn’t ask Windows to restart because Guest Tools isn’t responding."
    private static let linuxNotAsked = "Couldn’t send the restart request. Try again in a moment."
    private static let bootChanged = "The VM already restarted. The request was canceled."
}
