import Foundation

/// The app's side of `bridgevm app`: each call acts on the open library as the same control in a window does.
@MainActor
final class NativeRuntimeAppHandlers {
    private let appInstanceID: String
    private let validateOwner: () throws -> Void
    private let library: () -> LibraryModel?
    /// Each VM's last CLI start, which the CLI follows by asking again.
    private var starts: [String: (id: UUID, ticket: HvfGUIStartOperation, session: HvfEngineSession)] = [:]
    private var usedStarts: Set<UUID> = []
    /// Each VM's last CLI stop. It outlives the library's record of the run.
    private var stops: [String: HvfOwnedStopOperation] = [:]
    private var liveSnapshots: [String: NativeLiveSnapshot] = [:]

    init(appInstanceID: String, validateOwner: @escaping () throws -> Void, library: @escaping () -> LibraryModel?) {
        self.appInstanceID = appInstanceID; self.validateOwner = validateOwner; self.library = library
    }

    func answer(_ call: NativeRuntimeCall, expires: TimeInterval) throws -> any Encodable {
        let admit = { [validateOwner] in
            try validateOwner()
            guard ProcessInfo.processInfo.systemUptime < expires else { throw NativeRuntimeError.timedOut }
        }
        try admit()
        switch call {
        case let .status(id, digest):
            guard let model = library() else { throw NativeRuntimeError.snapshotUnavailable }
            return NativeRuntimeResponse(appInstanceID: appInstanceID, observedAt: Date().timeIntervalSince1970,
                sessions: try model.runtimeObservations(slug: id, requestedConfigurationIdentity: digest))
        case let .start(id, operation, app): return start(id, operation, app)
        case let .stop(id, run, force): return stop(id, run, force: force)
        case let .pause(id, run, change): return try pause(id, run, change, admit: admit)
        case let .liveSnapshot(id, run, name): return liveSnapshot(id, run: run, name: name, admit: admit)
        case let .liveSnapshotStatus(id, ticket):
            guard let observation = liveSnapshots[id], observation.ticket == ticket else {
                return NativeRuntimeReply<NativeLiveSnapshot>(reason: "Check the snapshot list before trying again.")
            }
            return NativeRuntimeReply(observation: observation)
        case let .restart(id, run, boot):
            guard let session = library()?.runningSession(vmID: id, run: run), session.guestBoot == boot,
                  session.catchUpForAppLaunch(), session.guestBoot == boot,
                  session.ownedProcessIdentity.map(NativeRuntimeProcessObservation.init) == run,
                  session.process?.isRunning == true, session.ownedController?.operation == nil,
                  session.ownedController?.liveHelperGeneration != nil else {
                return NativeRuntimeReply<Bool>(reason: "This run changed or stopped. Check the VM in BridgeVM.")
            }
            try admit()
            return session.requestGracefulRestart()
        case let .install(id, operation):
            guard let model = library() else {
                return NativeInstallResponse(disposition: .refused, refusal: .modelUnavailable)
            }
            do { return try model.requestOwnedInstall(vmID: id, operation) }
            catch let refusal as NativeInstallRefusal { return NativeInstallResponse(disposition: .refused, refusal: refusal) }
        case let .set(id, digest, setting):
            return library()?.setPreference(vmID: id, savedDigest: digest, setting) ?? .modelUnavailable
        }
    }

    private func start(_ vmID: String, _ operation: UUID, _ app: String) -> NativeRuntimeReply<NativeRuntimeStartObservation> {
        if let known = starts[vmID], known.id == operation { return .init(observation: observe(known.ticket, known.session)) }
        // The VM may have been stopped since, so a repeat never starts it again.
        guard app == appInstanceID, !usedStarts.contains(operation) else { return .init(reason: Self.startReplaced) }
        guard let model = library() else { return .init(reason: "Open the VM library in BridgeVM, then try again.") }
        switch model.requestCLIStart(vmID: vmID) {
        case let .refused(reason): return .init(reason: reason)
        case let .accepted(ticket, session):
            starts[vmID] = (operation, ticket, session); usedStarts.insert(operation)
            return .init(observation: observe(ticket, session))
        }
    }

    static let startReplaced = "BridgeVM was reopened or got another start of this VM. Check `bridgevm app status`, then try again."

    private func observe(_ ticket: HvfGUIStartOperation, _ session: HvfEngineSession) -> NativeRuntimeStartObservation {
        guard let outcome = ticket.outcome else { return .init(phase: .preparing) }
        guard case let .ownedLaunchAccepted(identity) = outcome else {
            return .init(phase: .failed, failure: outcome.failureText.map(session.guestText) ?? "The VM is already running.")
        }
        let target = NativeRuntimeProcessObservation(identity)
        guard let controller = session.ownedController, controller.identity == identity, session.guiStartOperation === ticket else {
            return .init(phase: .failed, target: target, failure: "This start is no longer current. Check the VM’s status in BridgeVM.")
        }
        // Termination can arrive before stdout delivers the reason a helper never started.
        if controller.runnerExit != nil, controller.firstHelperPID == nil, controller.completion == nil,
           controller.failure == nil, controller.operation == nil, session.startRefusal == nil {
            return .init(phase: .awaitingStartup, target: target)
        }
        if controller.completion?.failure == "rollbackCleanupFailed" {
            return .init(phase: .failed, target: target, failure: HvfRollback.cleanupFailure)
        }
        if controller.completion?.failure == "mediaAdmissionFailed" {
            return .init(phase: .failed, target: target, failure: HvfRuntimeStartOutcome.mediaAdmissionFailed)
        }
        // Only the known rollback sentences are safe to return, never arbitrary app diagnostics.
        if let message = [HvfRollback.cloneFailure, HvfRollback.copyFailure].first(where: { $0 == session.startRefusal }) {
            return .init(phase: .failed, target: target, failure: message)
        }
        // The first poll after adoption can already see a resume. Earlier polls belong to the previous run.
        let awaitingResume = ticket.expectsResume && !session.observedResume
        if session.startRefusal != nil || controller.failure != nil || controller.runnerExit != nil
            || controller.completion != nil || controller.operation != nil {
            // The window's explanation can include a private media path.
            let message = awaitingResume
                ? "Couldn’t confirm that the VM resumed. Check it in BridgeVM. If media is missing, put the original file back. "
                    + "Discarding suspended state loses open work and any temporary system-disk changes."
                : "Couldn’t confirm startup. Check the VM’s status in BridgeVM."
            return .init(phase: .failed, target: target, failure: message)
        }
        if !awaitingResume, controller.ready, controller.activeHelperGeneration == session.helperLogGeneration,
           let helper = controller.liveHelperPID {
            return .init(phase: .started, target: target, helperPID: helper)
        }
        return .init(phase: .awaitingStartup, target: target)
    }

    private func stop(_ vmID: String, _ run: NativeRuntimeProcessObservation, force: Bool) -> NativeRuntimeReply<NativeRuntimeStopObservation> {
        // The run ends once the VM is saved, which is not a shutdown.
        if !force, let session = library()?.runningSession(vmID: vmID, run: run), session.pause == .suspending {
            return .init(reason: session.beingSuspended)
        }
        if let known = stops[vmID], NativeRuntimeProcessObservation(known.target) == run {
            library()?.runningSession(vmID: vmID, run: run)?.continueStop(force: force)
            return .init(observation: .init(known.observation))
        }
        let refused: NativeRuntimeStopRefused
        if let model = library() {
            switch model.requestOwnedRuntimeStop(vmID: vmID, run: run) {
            case let .accepted(ticket)?, let .existing(ticket)?:
                stops[vmID] = ticket
                model.runningSession(vmID: vmID, run: run)?.continueStop(force: force)
                return .init(observation: .init(ticket.observation))
            case .refused(.operationConflict)?: refused = .stopInProgress
            case .refused(.supervisionUnavailable)?: refused = .unsupportedRuntime
            case .refused?: refused = .notOwned
            case nil: refused = .targetUnavailable
            }
        } else { refused = .modelUnavailable }
        return .init(reason: refused.reason)
    }

    private func liveSnapshot(_ id: String, run: NativeRuntimeProcessObservation, name: String?,
                              admit: @escaping () throws -> Void) -> NativeRuntimeReply<NativeLiveSnapshot> {
        guard let session = library()?.runningSession(vmID: id, run: run),
              session.lastOwnedExit?.identity != session.ownedProcessIdentity, session.process?.isRunning == true else {
            return .init(reason: NativeRuntimeStopRefused.notOwned.reason)
        }
        let ticket = UUID()
        let work = session.takeQuickSnapshot(name: name, admit: { [weak session] in
            try admit()
            guard let session, session.ownedProcessIdentity.map(NativeRuntimeProcessObservation.init) == run,
                  session.process?.isRunning == true else { throw NativeRuntimeStopRefused.notOwned }
        }) { [weak self] result in
            guard let self, liveSnapshots[id]?.ticket == ticket else { return }
            switch result {
            case let .success(saved):
                liveSnapshots[id] = NativeLiveSnapshot(ticket: ticket, snapshotID: saved.id, warning: saved.warning)
            case let .failure(error):
                liveSnapshots[id] = NativeLiveSnapshot(ticket: ticket, failure: session.guestText(HvfWindowsSnapshotModel.message(for: error, operation: .create)))
            }
        }
        guard work != nil else {
            return .init(reason: session.guestText(session.liveSnapshotBlocker
                ?? "The VM isn’t ready for a snapshot. Wait until it is running and other operations finish, then try again."))
        }
        let started = NativeLiveSnapshot(ticket: ticket)
        liveSnapshots[id] = started
        return .init(observation: started)
    }

    /// One request on the run's own input channel. Only the probe's later BVPAUSE record confirms the change.
    private func pause(_ vmID: String, _ run: NativeRuntimeProcessObservation, _ change: NativeRuntimeCall.Pause,
                       admit: @escaping () throws -> Void) throws -> NativeRuntimeReply<Bool> {
        guard let model = library() else { return .init(reason: NativeRuntimeStopRefused.modelUnavailable.reason) }
        guard let session = model.runningSession(vmID: vmID, run: run), session.lastOwnedExit?.identity != session.ownedProcessIdentity,
              session.process?.isRunning == true else { return .init(reason: NativeRuntimeStopRefused.notOwned.reason) }
        guard session.pauseAvailable, session.ownedController?.operation == nil,
              session.ownedController.map({ $0.liveHelperGeneration != nil }) != false else {
            return .init(reason: "Wait until the VM is running in BridgeVM, then try again.")
        }
        let outcome = switch change {
        case .pause: session.requestPause(admit: admit)
        case .suspend: session.requestSuspend(admit: admit)
        case .resume: session.requestResume(admit: admit)
        }
        return .init(observation: outcome.message == nil, reason: outcome.message)
    }
}

extension LibraryModel {
    /// The VM's session that owns this run now.
    func runningSession(vmID: String, run: NativeRuntimeProcessObservation) -> HvfEngineSession? {
        runtimeRecords(slug: vmID).map(\.session).first {
            $0.ownedProcessIdentity.map(NativeRuntimeProcessObservation.init) == run
        }
    }

    func requestOwnedRuntimeStop(vmID: String, run: NativeRuntimeProcessObservation) -> HvfOwnedStopAdmission? {
        guard let session = runningSession(vmID: vmID, run: run), let identity = session.ownedProcessIdentity else { return nil }
        return session.requestOwnedStop(target: identity, operationID: UUID())
    }
}

/// A CLI start is the library's own Start: the GUI start ticket and its session, or the refusal sentence.
@MainActor
enum NativeRuntimeStartAdmission {
    case accepted(HvfGUIStartOperation, HvfEngineSession)
    case refused(String)
}
