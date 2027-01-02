#if canImport(AppKit)
import AppKit

enum ControlDisplayCloseChoice: String, CaseIterable {
    case background, pause, suspend, shutdown, cancel
    var title: String {
        switch self {
        case .background: return "Keep Running in the Background"
        case .pause: return "Pause"
        case .suspend: return "Suspend"
        case .shutdown: return "Shut Down"
        case .cancel: return "Cancel"
        }
    }
}

enum ControlDisplayClosePlan: Equatable {
    case close, ask([ControlDisplayCloseChoice]), apply(ControlDisplayCloseChoice)
    /// A paused VM stays paused and one already stopping goes on stopping, so their window closes
    /// without a question. Shut down is offered only when the Shut Down button would work.
    @MainActor
    static func make(session: HvfEngineSession, quitting: Bool, remembered: ControlDisplayCloseChoice?) -> Self {
        guard session.hasActiveRuntimeWork, !quitting, !session.pause.showsResume, session.pause != .suspending,
              session.connectionState != .stopping else { return .close }
        let canPause = session.pauseAvailable && session.pause == .running
        let canStop = session.ownedProcessIdentity != nil && !session.runtimeStartupWorkerPending
        let choices = ControlDisplayCloseChoice.allCases.filter {
            ($0 != .pause || canPause) && ($0 != .suspend || session.suspendAvailable) && ($0 != .shutdown || canStop)
        }
        // A choice made for an ordinary VM must not silently throw away saved files in this one.
        if let remembered, remembered != .cancel, choices.contains(remembered),
           !(remembered == .shutdown && session.config.rollback),
           // Nor may closing the window again count as the second Suspend that cuts a file copy short.
           !(remembered == .suspend && session.fileDrops.hasPendingCopies) { return .apply(remembered) }
        return .ask(choices)
    }
}

@MainActor
enum ControlDisplayClose {
    static let preferenceKey = "runningDisplayCloseChoice"
    static var quitting = false
    static func alert(choices: [ControlDisplayCloseChoice], linux: Bool = false, discardChanges: Bool = false) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = HvfLinuxGuest.text("What should Windows do when you close this window?", linux: linux)
        if choices.contains(.suspend) {
            alert.informativeText = "Pause keeps the VM in your Mac’s memory. Suspend saves it to disk and frees that memory."
        }
        if discardChanges && choices.contains(.shutdown) {
            if !alert.informativeText.isEmpty { alert.informativeText += "\n\n" }
            alert.informativeText += HvfRollback.shutdownWarning
        }
        choices.forEach {
            let button = alert.addButton(withTitle: $0.title)
            if $0 == .cancel { button.keyEquivalent = "\u{1b}" }
        }
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = discardChanges && choices.contains(.shutdown)
            ? "Remember my choice (except Shut Down)" : "Remember my choice"
        return alert
    }
    static func remembered(defaults: UserDefaults = .standard) -> ControlDisplayCloseChoice? {
        defaults.string(forKey: preferenceKey).flatMap(ControlDisplayCloseChoice.init(rawValue:))
    }
    static func remember(_ choice: ControlDisplayCloseChoice?, defaults: UserDefaults = .standard) {
        defaults.set(choice == .cancel ? nil : choice?.rawValue, forKey: preferenceKey)
    }
    /// Keep a newly requested shutdown visible so the user can respond to unsaved work in Windows.
    enum Outcome { case notApplied, close, shutdownRequested }

    static func apply(_ choice: ControlDisplayCloseChoice, session: HvfEngineSession, report: (String) -> Void) -> Outcome {
        // Windows or the dashboard may already have stopped the VM while the question was open.
        if choice != .cancel, ControlDisplayClosePlan.make(session: session, quitting: quitting, remembered: nil) == .close {
            return .close
        }
        switch choice {
        case .cancel: return .notApplied
        case .background: return .close
        case .pause:
            if let message = session.requestPause().message { report(message); return .notApplied }
            return .close
        case .suspend:
            if let message = session.requestSuspend().message { report(message); return .notApplied }
            return .close
        case .shutdown:
            var message = ""
            let accepted = HvfRuntimeStopAction.perform(session: session,
                requestStop: { $0.stopOwned(expectedToken: $1.token) }, report: { message = $0 }, refresh: { session.poll() })
            guard accepted else { report(message); return .notApplied }
            return .shutdownRequested
        }
    }
}
#endif
