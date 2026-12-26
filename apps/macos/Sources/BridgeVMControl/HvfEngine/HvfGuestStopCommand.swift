import Foundation

/// The guest command a stop sends to Windows.
enum HvfGuestStopCommand: Equatable, Sendable {
    /// The user's Stop and quitting the app: Windows asks each app to close, so the user can still
    /// save, and an app with unsaved work holds the shutdown on Windows' own screen.
    case shutdown
    /// An explicit Force Stop: Windows closes apps without asking and turns off at once.
    case forceShutdown

    var line: String {
        switch self {
        case .shutdown: return "shutdown.exe /s /t 0"
        case .forceShutdown: return "shutdown.exe /p /f"
        }
    }
}

/// What Windows is doing while a Stop waits, for the stop controls.
enum HvfGuestStopWait: Equatable, Sendable {
    case waitingForGuestAgent, windowsClosingApps, windowsStillRunning
    /// After Force Stop.
    case turningOff

    func message(linux: Bool, discardChanges: Bool = false) -> String {
        if discardChanges && self != .turningOff {
            let status = self == .windowsStillRunning ? "The VM is still running." : "Shutdown requested."
            let retry = linux && self == .windowsStillRunning ? " Shut Down Again may stop Linux without asking." : ""
            return status + " " + HvfRollback.shutdownWarning + retry
        }
        guard linux else { return message }
        switch self {
        case .waitingForGuestAgent, .windowsClosingApps:
            return "BridgeVM first presses the power button in Linux. During startup this can take half a minute. "
                + "Answer any prompt in the VM window. A retry may ask the guest agent to shut down Linux directly."
        case .windowsStillRunning:
            return "Linux is still running. Check the VM window for prompts or updates. "
                + "Save your work before choosing Shut Down Again: the guest agent may shut down Linux without asking."
        case .turningOff: return message
        }
    }

    var message: String {
        switch self {
        case .waitingForGuestAgent:
            return "Waiting for Guest Tools to accept the shutdown request. To stop waiting, use Force Stop."
        case .windowsClosingApps:
            return "Windows is closing apps. Save any open work in the VM window, or use Force Stop to shut down now."
        case .windowsStillRunning:
            return "Windows is still running. Look at the VM window. If it’s installing updates, let them finish. If Windows is locked, sign in; if an app blocks the shutdown, close it. Then choose Shut Down Again. Force Stop turns the VM off now."
        case .turningOff:
            return "Turning the VM off. This can take half a minute."
        }
    }
}
