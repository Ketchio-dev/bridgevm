import Foundation

struct NativeCLIRuntimeStop: Encodable {
    let schema = "bridgevm.app-stop.v2"
    let scope = "app-owned-runtime-control"
    let vmID: String
    let libraryPath: String
    let target: NativeRuntimeStopTarget?
    let operationID: String?
    let complete: Bool
    let observation: NativeRuntimeStopObservation?
    let unavailableReason: String?

    /// The guest had not shut down when the wait ended. The VM still runs, and the app keeps waiting for it.
    static let stillShuttingDown = "stillShuttingDown"
    var exitStatus: Int32 { complete ? 0 : unavailableReason == Self.stillShuttingDown ? 3 : 1 }

    static func run(rootURL: URL, id: String, force: Bool = false) -> Self {
        var libraryPath = rootURL.path, target: NativeRuntimeStopTarget?
        var observation: NativeRuntimeStopObservation?, failure: String?
        do {
            let cli = try NativeCLITarget(rootURL: rootURL, id: id)
            libraryPath = cli.library.identity.canonicalPath
            let run = try selectTarget(cli.status())
            target = run
            (observation, failure) = NativeCLIWaiter.wait(seconds: force ? 60 : 175, query: {
                try NativeRuntimeClient.query(library: cli.library, .stop(vmID: id, run: .init(token: run.runToken, processID: run.processID), force: force))
            }, ended: { observation in
                switch observation.phase {
                case .completed: return .success(())
                case .unconfirmed: return .failure(.init(reason: observation.failure?.rawValue ?? "cleanupFailed"))
                case .guestGrace, .cancelling, .awaitingRunnerExit: return nil
                }
            })
            if failure == "deadlineExceeded", observation?.phase == .guestGrace { failure = stillShuttingDown }
        } catch { failure = (error as? NativeRuntimeStopRefused)?.reason ?? NativeCLITarget.reason(error) }
        return Self(vmID: id, libraryPath: libraryPath, target: target, operationID: observation?.operationID,
                    complete: failure == nil, observation: observation, unavailableReason: failure)
    }

    static func selectTarget(_ status: NativeRuntimeResponse) throws -> NativeRuntimeStopTarget {
        let active = status.sessions.filter { $0.ownership == .owned }
        if active.isEmpty, status.sessions.contains(where: { $0.pendingStart == true }) {
            throw NativeRuntimeStopRefused.startPending
        }
        if active.isEmpty, status.sessions.contains(where: { $0.ownership == .attachedObservation }) {
            throw NativeRuntimeStopRefused.unsupportedRuntime
        }
        let candidates = active.isEmpty ? status.sessions.filter { $0.ownership == .ownedExitObserved } : active
        guard !candidates.isEmpty else { throw NativeRuntimeStopRefused.targetUnavailable }
        guard candidates.count == 1, let session = candidates.first else { throw NativeRuntimeStopRefused.ambiguousTarget }
        guard let process = session.ownedProcess ?? session.lastOwnedExit?.process else {
            throw NativeRuntimeStopRefused.targetUnavailable
        }
        return .init(appInstanceID: status.appInstanceID, runToken: process.token, processID: process.processID)
    }
}

/// Text names the result in plain words; run tokens, PIDs, operation IDs and the scope stay in --json.
extension NativeCLIRuntimeStop {
    static let unconfirmed = "Check the VM in BridgeVM, and choose Force Stop if it’s still running."

    var text: String {
        if unavailableReason == NativeRuntimeStopRefused.targetUnavailable.reason {
            return "\(vmID) isn’t running in BridgeVM, so there was nothing to stop.\n"
        }
        if unavailableReason == NativeRuntimeStopRefused.startPending.reason {
            return NativeRuntimeStopRefused.startPending.reason + "\n"
        }
        if unavailableReason == Self.stillShuttingDown {
            return """
            \(vmID) is still running. Let updates finish. If the screen is locked, sign in; if an app blocks shutdown, save your work before closing it.
            If Discard changes at shutdown is on, copy important files outside the VM first.
            Run `bridgevm app stop \(NativeCLITextValue.target(vmID, libraryPath: libraryPath))` to wait again. This may request shutdown again.
            `--force` can lose unsaved work and interrupt updates. It waits up to a minute for confirmation.

            """
        }
        var lines = [complete ? "Stopped \(vmID)." : "Couldn’t confirm that \(vmID) stopped."]
        if !complete, let status = observation?.phase.cliStatus { lines.append("Status: \(status)") }
        // Every stop failure the app reports (any code) ends in this phase.
        if observation?.phase == .unconfirmed {
            lines.append(Self.unconfirmed)
        } else if let unavailableReason {
            lines.append(NativeCLIReason.sentence(unavailableReason, vmID: vmID, action: "stopping", libraryPath: libraryPath))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

extension NativeRuntimeStopObservation.Phase {
    /// Where an unfinished stop got to; a finished one is named by the result line.
    var cliStatus: String? {
        switch self {
        case .guestGrace: return "Waiting for the VM to shut down"
        case .cancelling: return "Turning off the VM"
        case .awaitingRunnerExit: return "Waiting for the VM to close"
        case .completed, .unconfirmed: return nil
        }
    }
}
