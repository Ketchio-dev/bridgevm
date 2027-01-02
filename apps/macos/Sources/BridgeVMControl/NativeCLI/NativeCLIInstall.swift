import Foundation

enum NativeCLIInstall {
    static func run(rootURL: URL, id: String, operation: NativeRuntimeCall.Install) -> NativeCLIInstallResult {
        var appInstanceID: String?, libraryPath = rootURL.path
        func result(_ response: NativeInstallResponse?, unavailable: String?) -> NativeCLIInstallResult {
            .init(command: operation.rawValue, vmID: id, libraryPath: libraryPath, appInstanceID: appInstanceID,
                  disposition: response?.disposition, observation: response?.observation, unavailableReason: unavailable,
                  complete: unavailable == nil && (operation != .install
                      || ![.failed, .cancelling, .cancelled].contains(response?.observation?.phase)))
        }
        do {
            let target = try NativeCLITarget(rootURL: rootURL, id: id)
            libraryPath = target.library.identity.canonicalPath
            // The app retains an active installation even if its registration disappears.
            let missing = target.saved.state == .missing
            func unknownID() -> NativeCLIInstallResult { result(nil, unavailable: NativeLibraryConfigLoader.unknownID(id)) }
            if missing && operation == .install { return unknownID() }
            do { appInstanceID = try target.status().appInstanceID }
            catch NativeRuntimeError.ownerUnavailable where missing { return unknownID() }
            let response = try NativeRuntimeClient.query(library: target.library, .install(vmID: id, operation),
                                                         as: NativeInstallResponse.self)
            if missing && response.refusal == .targetUnavailable { return unknownID() }
            return result(response, unavailable: response.refusal?.rawValue)
        } catch { return result(nil, unavailable: NativeCLITarget.reason(error)) }
    }
}

struct NativeCLIInstallResult: Encodable {
    let schema = "bridgevm.app-install-command.v2"
    let scope = "app-owned-install"
    let command: String
    let vmID: String
    let libraryPath: String
    let appInstanceID: String?
    let disposition: NativeInstallResponse.Disposition?
    let observation: NativeInstallObservation?
    let unavailableReason: String?
    let complete: Bool

    /// Text names the result in plain words; operation IDs and the scope stay in --json.
    var text: String {
        var lines = ["Windows installation: \(vmID)"]
        switch disposition {
        case .accepted?:
            if observation?.phase != .failed { lines.append("Installation started.") }
        case .existing?:
            lines.append(observation?.phase == .cancelling
                ? "No new installation started. Wait for cancellation to finish before you retry."
                : "An installation is already running.")
        case .cancelAccepted?: lines.append("Cancel requested.")
        case .status?, .refused?, nil: break
        }
        if let observation {
            lines.append("Status: \(observation.phase.cliStatus)")
            if let seconds = observation.elapsedSeconds { lines.append("Elapsed: \(seconds) s") }
            if let activity = observation.sourceActivity { lines.append(NativeCLITextValue.escaped(activity)) }
            if let index = observation.editionIndex {
                let label = HvfWindowsInstallRequest.editionLabel(index: index, name: observation.editionName)
                lines.append("Edition: " + NativeCLITextValue.escaped(label))
            }
            if let failure = observation.failure { lines.append(failure) }
            if !observation.logTail.isEmpty { lines.append("Recent log:\n" + observation.logTail.joined(separator: "\n")) }
            let target = NativeCLITextValue.target(vmID, libraryPath: libraryPath)
            lines.append(observation.cliNextAction(target: target))
            if observation.canCancel { lines.append("To cancel, run `bridgevm app install-cancel \(target)`.") }
        }
        if let unavailableReason {
            lines.append(NativeCLIReason.sentence(unavailableReason, vmID: vmID, action: "installing", libraryPath: libraryPath))
        }
        return lines.joined(separator: "\n") + "\n" }
}

extension NativeInstallObservation {
    func cliNextAction(target: String) -> String {
        switch phase {
        case .done,
             .failed where failure == HvfWindowsInstallFinalization.PublishedButUnconfirmed.message:
            return "Next: run `bridgevm app readiness \(target)`, and start the VM only if it’s ready."
        case .failed where failure == HvfWindowsInstallPlan.invalidDiskSize:
            return "In BridgeVM, select this VM and choose New VM… to choose a disk size."
        case .failed where failure.map(HvfWindowsInstallSession.retryIsUseless) == true:
            return "In BridgeVM, select this VM and choose New VM… to reuse its ISO with new drivers."
        case .failed, .cancelled:
            return "To try again, run `bridgevm app install \(target)`."
        case .validating, .preparingSource, .installing, .finalizing,
             .recovering, .cancelling:
            return "To follow progress, run `bridgevm app install-status \(target)`."
        }
    }
}

extension NativeInstallObservation.Phase {
    /// The app's installation step names, with the CLI's “canceled” spelling.
    var cliStatus: String {
        switch self {
        case .validating: return "Checking installation files"
        case .preparingSource: return "Preparing installation media"
        case .installing: return "Installing Windows"
        case .finalizing: return "Saving the VM"
        case .recovering: return "Recovering the installation"
        case .cancelling: return "Canceling"
        case .done: return "Complete"
        case .failed: return "Failed"
        case .cancelled: return "Canceled"
        }
    }
}
