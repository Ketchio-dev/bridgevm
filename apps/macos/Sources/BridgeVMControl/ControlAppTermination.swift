#if canImport(AppKit)
import AppKit

/// One VM run whose runner the app's exit would cancel (its owner input closes).
@MainActor
protocol ControlAppTerminationSession: AnyObject {
    /// True until the run's teardown is confirmed, or while a start may still spawn a runner.
    var blocksAppTermination: Bool { get }
    var isInstallation: Bool { get }
    var discardsChangesAtShutdown: Bool { get }
    var requiresTerminationWait: Bool { get }
    /// Its state is being saved, after which the run ends by itself: quitting waits and asks it nothing.
    var isSuspending: Bool { get }
    var isSuspended: Bool { get }
    var canSuspendForQuit: Bool { get }
    /// True when the user must first read what a suspend would cut short. Suspend and Quit chosen again goes ahead.
    func warnBeforeTerminationSuspend() -> Bool
    func requestTerminationSuspend() -> Bool
    /// The VM the deadline alert names while it is still shutting down; nil keeps the plain sentence.
    var terminationName: String? { get }
    /// The user's Stop; repeating it joins the stop already admitted.
    func requestTerminationStop()
    /// Force Stop for a stop that is still waiting on Windows.
    func requestTerminationForceStop()
    /// Reads the run's progress where its own default-mode timer cannot fire.
    func pollTerminationWait()
}

extension ControlAppTerminationSession {
    var isInstallation: Bool { false }
    var discardsChangesAtShutdown: Bool { false }
    var requiresTerminationWait: Bool { false }
    var isSuspending: Bool { false }
    var isSuspended: Bool { false }
    var canSuspendForQuit: Bool { false }
    func warnBeforeTerminationSuspend() -> Bool { false }
    func requestTerminationSuspend() -> Bool { false }
    var terminationName: String? { nil }
}

/// Quitting saves or shuts down each running VM and exits only after every run's teardown is confirmed,
/// so the library owner lock is released after the stops (`applicationWillTerminate`).
/// A VM being suspended is only waited for; if it runs on instead, the quit is cancelled.
/// A file from Windows still being saved on the Mac is waited for too.
@MainActor
final class ControlAppTermination {
    enum QuitReason: Equatable, Sendable {
        case user
        /// The system asked: no question first, the stops simply run.
        case logoutRestartOrShutdown
    }

    enum DeadlineChoice: Equatable, Sendable { case forceStop, keepWaiting, cancelQuit, quitAnyway }
    enum QuitChoice { case shutDown, suspend, cancel }

    struct QuitPrompt {
        let running: Int
        var installs = 0
        var discardsChanges = false
        var canSuspend = false

        func choice(for response: NSApplication.ModalResponse) -> QuitChoice {
            switch response {
            case .alertFirstButtonReturn: return canSuspend ? .suspend : .shutDown
            case .alertSecondButtonReturn where canSuspend: return .shutDown
            default: return .cancel
            }
        }
    }

    struct Presenter {
        var confirmQuit: @MainActor (QuitPrompt) -> QuitChoice
        /// Asked each time Windows has not turned off by the deadline, naming the VMs still running.
        /// `afterForce` offers quitting anyway.
        var decideAtDeadline: @MainActor (_ afterForce: Bool, _ running: [ControlAppTerminationSession],
                                          _ stillRunning: @escaping @MainActor () -> Bool) -> DeadlineChoice
        var confirmAfterPreparation: @MainActor () -> Bool = { false }
        var revealLibrary: @MainActor () -> Void = {}
        /// Shows each VM Windows is shutting down in, so a Windows app asking to save is seen, or whose window says
        /// why it wasn't suspended.
        var showShuttingDown: @MainActor ([ControlAppTerminationSession]) -> Void = { _ in }
    }

    static let deadline: TimeInterval = 60
    /// A save that started has no time limit of its own. One stuck this long (a drive that stopped
    /// answering) cancels the quit and is left alone; a large VM on a slow drive takes several minutes.
    static let suspendLimit: TimeInterval = 15 * 60

    private let sessions: @MainActor () -> [ControlAppTerminationSession]
    private let presenter: Presenter
    private let reply: @MainActor (Bool) -> Void
    private let now: () -> TimeInterval
    private let preparationLibrary: @MainActor () -> LibraryModel?
    private let retryQuit: @MainActor () -> Void
    private let savingFiles: @MainActor () -> Bool
    /// Only runs the user agreed to stop may receive a shutdown. A requested save must leave a session to resume.
    private var pending: (stop: [ControlAppTerminationSession], save: [ControlAppTerminationSession])?
    private var forced = false
    private var deciding = false
    private var deadlineAt: TimeInterval = 0
    private var suspendLimitAt: TimeInterval = 0
    /// Set once only files being saved are left to wait for.
    private var savingLimitAt: TimeInterval?
    /// Quit Anyway was chosen while another VM was still being saved.
    private var quitsAfterSuspend = false
    private var timer: Timer?

    init(sessions: @escaping @MainActor () -> [ControlAppTerminationSession], presenter: Presenter,
         reply: @escaping @MainActor (Bool) -> Void,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         preparationLibrary: @escaping @MainActor () -> LibraryModel? = { nil },
         retryQuit: @escaping @MainActor () -> Void = {},
         savingFiles: @escaping @MainActor () -> Bool = { HvfDragOutOffer.savingFiles }) {
        self.sessions = sessions; self.presenter = presenter; self.reply = reply; self.now = now
        self.preparationLibrary = preparationLibrary; self.retryQuit = retryQuit
        self.savingFiles = savingFiles
    }

    func shouldTerminate(reason: QuitReason) -> NSApplication.TerminateReply {
        guard pending == nil else { return .terminateCancel } // the pending quit answers for itself
        if let library = preparationLibrary(), library.vmPreparationInProgress {
            if reason == .user { finishPreparationBeforeQuit(library) } else { explainSystemQuitRefused(library) }
            return .terminateCancel
        }
        let blocked = blocking()
        if blocked.isEmpty, !savingFiles() { return .terminateNow }
        var running = blocked.filter { !$0.isSuspending }
        var choice = QuitChoice.shutDown
        if reason == .user, !running.isEmpty {
            let installs = running.filter(\.isInstallation).count
            let prompt = QuitPrompt(running: running.count - installs, installs: installs,
                                    discardsChanges: running.contains(where: \.discardsChangesAtShutdown),
                                    canSuspend: installs == 0 && running.allSatisfy(\.canSuspendForQuit))
            choice = presenter.confirmQuit(prompt)
            // The question can outlive a run, or a new one could have started without a warning.
            guard choice != .cancel, let current = activeRuns(among: running) else { return .terminateCancel }
            running = current
            if choice == .suspend {
                guard prompt.canSuspend, running.allSatisfy(\.canSuspendForQuit) else { return .terminateCancel }
                // Every VM says so before any is saved: a VM already saving would end though the quit is cancelled.
                let warned = running.filter { $0.warnBeforeTerminationSuspend() }
                guard warned.isEmpty else {
                    presenter.revealLibrary()
                    presenter.showShuttingDown(warned) // the library shows only the selected VM's warning
                    return .terminateCancel
                }
                for session in running {
                    guard session.requestTerminationSuspend() else {
                        presenter.revealLibrary()
                        return .terminateCancel
                    }
                }
            }
        }
        let stops = choice == .shutDown ? running : []
        pending = (stops, choice == .suspend ? running : [])
        forced = false; quitsAfterSuspend = false; savingLimitAt = nil
        deadlineAt = now() + Self.deadline
        suspendLimitAt = now() + Self.suspendLimit
        stops.forEach { $0.requestTerminationStop() }
        if !stops.isEmpty { presenter.showShuttingDown(stops.filter { !$0.isInstallation }) }
        startPolling()
        return .terminateLater
    }

    static let preparationHeldSystemQuit = "Your Mac didn’t log out, restart or shut down because BridgeVM is "
        + "still preparing VM files. Try again when it finishes."

    /// macOS asks nothing and would cut the copy short, so the quit is refused; the library says why.
    private func explainSystemQuitRefused(_ library: LibraryModel) {
        if library.operationError == nil { library.operationError = Self.preparationHeldSystemQuit }
        presenter.revealLibrary()
    }

    private func finishPreparationBeforeQuit(_ library: LibraryModel) {
        if library.quitAfterVMPreparation == nil {
            // Not from a main queue block: AppKit waits inside terminate(_:) for a file still being saved,
            // and that queue would run nothing until it returned.
            let retry = { [weak self] in
                RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { self?.retryQuit() } }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
            // runModal can deliver the worker's completion before the user answers.
            // Remember success during that interval. A failure clears the intent.
            var finished = false
            library.quitAfterVMPreparation = VMPreparationQuit(confirmed: false) { finished = true }
            guard presenter.confirmAfterPreparation() else {
                library.quitAfterVMPreparation = nil
                return
            }
            if finished { retry(); return }
            guard library.quitAfterVMPreparation != nil else { return }
            library.quitAfterVMPreparation = VMPreparationQuit(confirmed: true, onSuccess: retry)
        }
        if library.firstRunImportBusy && !library.preparingNewVM {
            library.selectedID = LibraryModel.firstRunImportSelectionID
        }
        presenter.revealLibrary()
    }

    /// One wait step: re-requests stops a pending start could not take yet, answers AppKit once
    /// every run is down, and asks the user at the deadline.
    func poll() {
        guard let pending, !deciding else { return }
        guard let running = activeRuns(among: pending.stop),
              pending.save.allSatisfy({ $0.blocksAppTermination || $0.isSuspended }) else {
            finish(false)
            presenter.revealLibrary()
            return
        }
        if blocking().contains(where: \.isSuspending) {
            guard now() < suspendLimitAt else { finish(false); return }
            guard !running.isEmpty, !quitsAfterSuspend else { return }
        }
        guard !running.isEmpty, !quitsAfterSuspend else { finishOnceFilesAreSaved(); return }
        running.forEach { $0.requestTerminationStop() }
        // Publication cannot be interrupted; pre-commit cancellation keeps the normal quit choices.
        guard !running.contains(where: \.requiresTerminationWait), now() >= deadlineAt else { return }
        deciding = true
        let choice = presenter.decideAtDeadline(forced, running) { [weak self] in
            guard let self else { return false }
            self.blocking().forEach { $0.pollTerminationWait() }
            return self.activeRuns(among: pending.stop)?.isEmpty == false
        }
        deciding = false
        guard self.pending != nil else { return }
        switch choice {
        case .forceStop:
            forced = true
            activeRuns(among: pending.stop)?.forEach { $0.requestTerminationForceStop() }
        case .keepWaiting: break
        case .cancelQuit: finish(false); return
        case .quitAnyway: quitsAfterSuspend = true; poll(); return // exiting now would cut another VM's save short
        }
        deadlineAt = now() + Self.deadline
        if blocking().isEmpty { finishOnceFilesAreSaved() }
    }

    /// Past the limit the quit goes on: a cut copy never gets its name, and the original is still in Windows.
    private func finishOnceFilesAreSaved() {
        if savingFiles() {
            let limit = savingLimitAt ?? now() + Self.suspendLimit
            savingLimitAt = limit
            guard now() >= limit else { return }
        }
        finish(true)
    }

    private func blocking() -> [ControlAppTerminationSession] { sessions().filter(\.blocksAppTermination) }

    /// A failed save or a new run can leave a VM running that the user never agreed to shut down.
    private func activeRuns(among approved: [ControlAppTerminationSession]) -> [ControlAppTerminationSession]? {
        let active = blocking().filter { !$0.isSuspending }
        guard active.allSatisfy({ run in approved.contains { $0 === run } }) else { return nil }
        return active
    }

    private func finish(_ quit: Bool) {
        pending = nil
        timer?.invalidate(); timer = nil
        reply(quit)
    }

    /// `terminateLater` and alerts run the main run loop in the modal panel mode only, where the
    /// sessions' own default-mode polling timers do not fire; this one polls them there.
    private func startPolling() {
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            // A run-loop timer on the main run loop: its callout runs on the main thread, outside any
            // queued main-actor job, so the deadline question below can run its own modal loop.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.blocking().forEach { $0.pollTerminationWait() }
                self.poll()
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        self.timer = timer
    }
}

extension ControlAppTermination.QuitReason {
    /// The quit Apple Event's `kAEQuitReason` names a logout, restart or shutdown (or a system
    /// "quit all"); Cmd+Q, the Dock's Quit and the last window carry no reason.
    static func current(_ event: NSAppleEventDescriptor? = NSAppleEventManager.shared().currentAppleEvent) -> Self {
        guard let event, event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEQuitApplication),
              let why = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
                ?? event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else { return .user }
        let reason = why.typeCodeValue != 0 ? why.typeCodeValue : why.enumCodeValue
        let system: [OSType] = [kAEQuitAll, kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart,
                                kAEShowShutdownDialog, kAEShutDown].map { OSType($0) }
        return system.contains(reason) ? .logoutRestartOrShutdown : .user
    }
}

extension LibraryModel {
    /// A Move, Duplicate or Delete counts too: quitting mid-copy left a moved VM hidden from the
    /// library at the next launch, a half-made duplicate, or a half-deleted entry.
    var vmPreparationInProgress: Bool {
        preparingNewVM || firstRunImportBusy || !movingSlugs.isEmpty || !cloneJobs.isEmpty
            || !deletingSlugs.isEmpty || appRuntimeSessions().contains { $0.preparingSnapshot || $0.dataDiskExport != nil || $0.dataDiskImport != nil }
    }

    func finishVMPreparation(succeeded: Bool) {
        guard let request = quitAfterVMPreparation else { return }
        if succeeded && vmPreparationInProgress { return }
        quitAfterVMPreparation = nil
        if succeeded { request.onSuccess() }
    }
}

extension ControlAppTermination.Presenter {
    static let alerts = Self(
        confirmQuit: { $0.choice(for: quitAlert($0).runModal()) },
        decideAtDeadline: { afterForce, running, stillRunning in
            let alert = shutdownDelayAlert(afterForce: afterForce, running: running)
            // Every run may still stop while the question is open: then the quit goes on by itself.
            let watcher = Timer(timeInterval: 0.25, repeats: true) { _ in
                MainActor.assumeIsolated { if !stillRunning() { NSApp.abortModal() } }
            }
            RunLoop.main.add(watcher, forMode: .modalPanel)
            defer { watcher.invalidate() }
            switch alert.runModal() {
            case .alertSecondButtonReturn: return afterForce ? .quitAnyway : .forceStop
            case .alertThirdButtonReturn: return .cancelQuit
            default: return .keepWaiting
            }
        },
        confirmAfterPreparation: {
            let alert = NSAlert()
            alert.messageText = "Finish preparing VM files and quit BridgeVM?"
            alert.informativeText = "You can follow progress or cancel the quit request while BridgeVM prepares the files."
            alert.addButton(withTitle: "Finish Then Quit")
            alert.addButton(withTitle: "Keep Using BridgeVM").keyEquivalent = "\u{1b}"
            return alert.runModal() == .alertFirstButtonReturn
        },
        revealLibrary: { ControlLibraryWindow.show() },
        showShuttingDown: { sessions in
            for case let session as HvfEngineSession in sessions where !HvfDisplayWindowController.hasVisibleDisplay(for: session) {
                HvfDisplayWindowController.present(session: session, title: session.displayTitle)
            }
        })

    private static let discardWarning = "Shutting down a VM with “Discard changes at shutdown” enabled erases changes to its system disk, including saved files. Copy files you need outside the VM first."

    /// The question before any stop or save.
    static func quitAlert(_ prompt: ControlAppTermination.QuitPrompt) -> NSAlert {
        let running = prompt.running, installs = prompt.installs
        let alert = NSAlert()
        if installs > 0 {
            alert.messageText = "Quit BridgeVM during Windows installation?"
            alert.informativeText = "BridgeVM waits for installations already being saved and cancels the rest. To start over after cancellation, open the VM in your library."
            if running > 0 {
                alert.informativeText += running == 1 ? " The running VM will also shut down." : " The \(running) running VMs will also shut down."
            }
        } else if prompt.canSuspend {
            alert.messageText = running == 1 ? "Quit BridgeVM with a VM running?" : "Quit BridgeVM with \(running) VMs running?"
            alert.informativeText = "Suspend saves open apps to disk so you can resume from the library. Shut Down closes the apps and may ask you to save your work."
            alert.addButton(withTitle: "Suspend and Quit")
        } else {
            alert.messageText = "Shut down \(running == 1 ? "the running VM" : "the \(running) running VMs") and quit BridgeVM?"
            alert.informativeText = "BridgeVM quits when shutdown is complete."
            if !prompt.discardsChanges { alert.informativeText += " Apps in the VM may ask you to save your work first." }
        }
        if prompt.discardsChanges { alert.informativeText += "\n\n" + discardWarning }
        alert.addButton(withTitle: installs > 0 ? "Quit BridgeVM" : "Shut Down and Quit").hasDestructiveAction = prompt.discardsChanges
        alert.addButton(withTitle: installs > 0 ? "Keep Using BridgeVM" : "Cancel").keyEquivalent = "\u{1b}"
        return alert
    }

    /// With two VMs running, the alert says which one is still shutting down.
    @MainActor static func shutdownDelayAlert(afterForce: Bool, running: [ControlAppTerminationSession] = []) -> NSAlert {
        let names = running.compactMap(\.terminationName)
        let alert = NSAlert()
        alert.alertStyle = .warning
        let quoted = names.map { "“\($0)”" }
        let subject = quoted.count > 1 ? quoted.dropLast().joined(separator: ", ") + " and " + quoted[quoted.count - 1] + " are"
            : (quoted.first ?? "The VM") + " is"
        alert.messageText = subject + (afterForce ? " still stopping." : " still shutting down.")
        alert.informativeText = afterForce
            ? "Quitting now stops the VM immediately. Unsaved work may be lost."
            : "An app may be waiting for you to save. Choose Cancel Quit to go back to the VM. Force Stop and Quit may lose unsaved work."
        if running.contains(where: \.discardsChangesAtShutdown) {
            alert.informativeText += "\n\n" + discardWarning
        }
        alert.addButton(withTitle: "Keep Waiting")
        alert.addButton(withTitle: afterForce ? "Quit Anyway" : "Force Stop and Quit").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel Quit").keyEquivalent = "\u{1b}"
        return alert
    }
}
#endif
