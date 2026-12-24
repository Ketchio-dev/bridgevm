import AppKit
import Foundation

@MainActor
enum LibraryDashboardPrimaryAction {
    static func perform(config: VMConfig, model: ControlModel, library: LibraryModel) {
        let saved = library.latestConfiguration(for: config)
        let launch = HvfEngineConfig.libraryVM(saved, rootURL: library.rootURL,
            e2eHostDiagnosticStopAdmitted: library.e2eHostDiagnosticStopAdmitted)
        perform(observedRunning: model.running,
            session: library.hvfRuntimeDetailSession(for: saved),
            requestStart: { session in
                guard let launch else { return .refused("Couldn’t read the saved VM configuration.") }
                return session.requestGUIStart(configuration: launch)
            },
            attach: { $0.attachIfStopped() },
            open: { HvfDisplayWindowController.open(session: $0, title: saved.name) },
            present: { HvfDisplayWindowController.present(session: $0, title: saved.name) },
            report: { model.statusNote = $0 })
    }

    static func stop(config: VMConfig, model: ControlModel, library: LibraryModel) {
        stop(session: library.hvfRuntimeDetailSession(for: config),
            requestStop: { $0.stopOwned(expectedToken: $1.token) },
            report: { model.statusNote = $0 }, refresh: model.refreshStatus)
    }
}

extension LibraryDashboardPrimaryAction {
    static func stop(
        session: HvfEngineSession?,
        requestStop: (HvfEngineSession, HvfOwnedRuntimeIdentity) -> HvfRuntimeStopOutcome,
        report: (String) -> Void,
        refresh: () -> Void
    ) {
        HvfRuntimeStopAction.perform(
            session: session, requestStop: requestStop, report: report, refresh: refresh)
    }
}

extension LibraryDashboardPrimaryAction {
    /// A running VM's Open Display uses `open` (App Windows ends and is forgotten for it), a Start `present` (the VM's
    /// window comes back as it was left, App Windows included); without `open`, both use `present`.
    static func perform(observedRunning: Bool, session: HvfEngineSession?,
                        requestStart: (HvfEngineSession) -> HvfGUIStartAdmission,
                        attach: (HvfEngineSession) -> Bool,
                        open: ((HvfEngineSession) -> Void)? = nil,
                        present: (HvfEngineSession) -> Void,
                        report: (String) -> Void) {
        guard let session else { report("Couldn’t open this VM. Press Command-K in the library window and choose Refresh Library, then try again."); return }
        func openDisplay() { if let open { open(session) } else { present(session) } }
        if session.hasActiveRuntimeWork && !session.runnerDiedWithoutCleanup { openDisplay(); return }
        if !observedRunning {
            switch requestStart(session) {
            case .accepted: report("Starting VM…"); present(session)
            case let .refused(reason): report(session.guestText(reason))
            }
            return
        }
        let attached = attach(session)
        guard attached || session.hasRetainedAttachment || session.process?.isRunning == true
                || session.hasPendingRuntimeStart || session.mayHaveOwnedWork else {
            report("Couldn’t open the display for the running VM."); return
        }
        openDisplay()
    }
}
