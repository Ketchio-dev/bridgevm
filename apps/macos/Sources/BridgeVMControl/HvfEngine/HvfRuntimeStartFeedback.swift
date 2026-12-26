import AppKit
import SwiftUI

extension HvfEngineSession {
    var runtimePendingWorkText: String? {
        if mutationReservation?.kind == .snapshot, snapshotModel.busy { return snapshotModel.status }
        if hasPendingRuntimeMutation { return "VM operation in progress…" }
        if let start = guiStartOperation, start.workerPending {
            return start.invalidationReason == nil ? guestText("Preparing to start Windows…") : "Waiting for startup cleanup…"
        }
        return nil
    }

    var runtimeSupervisionFailureText: String? {
        if driveDisconnected, hasActiveRuntimeWork { return guestText(HvfDriveDisconnect.text) }
        // A failed lifecycle receipt alone says nothing about storage, and must not hide
        // a specific startup error or the runner-death sentence.
        if guiStartFailureText == nil, diskSyncNotice.finalSaveFailed {
            return guestText("BridgeVM couldn’t finish saving the Windows disk at shutdown. Check your Mac’s free space and drive connection.")
        }
        if guiStartFailureText == nil, let runEndedText { return runEndedText }
        guard !runnerDiedWithoutCleanup, let controller = ownedController, controller.failure != nil,
              !controller.teardownConfirmed else { return nil }
        // The controls are all off by now; quitting still ends the run.
        return "This VM hasn’t finished stopping. Wait a minute. If nothing changes, quit and reopen BridgeVM."
    }

    /// A run that ended by itself with a failure: the VM process crashed or was killed, a restart
    /// failed, or the disk was still in use. It used to read "Windows has shut down.", like a
    /// shutdown from Windows' own Start menu.
    private var runEndedText: String? {
        if !hasPendingRuntimeStart, connectionState == .stopped, let startRefusal { return startRefusal }
        guard !hasPendingRuntimeStart, let controller = ownedController, controller.operation == nil,
              controller.teardownConfirmed else { return nil }
        switch controller.completion?.failure {
        case "rollbackCleanupFailed": return HvfRollback.cleanupFailure
        case "mediaAdmissionFailed": return HvfRuntimeStartOutcome.mediaAdmissionFailed
        case "helperFailed": return guestText("Windows stopped unexpectedly. You can start it again.")
        case "startupFailed": return HvfRuntimeStartOutcome.didNotStart
        default: return nil
        }
    }

    /// What the dashboard, the display window and the Advanced view say about a run that needs
    /// attention: a disk not saved at shutdown or lost contact, else a start that failed.
    var runtimeFailureText: String? {
        runtimeSupervisionFailureText ?? guiStartFailureText
            ?? (connectionState == .stopped ? displayDriverRestartNote : nil)
    }

    var guiStartFailureText: String? {
        if let text = guiStartOperation?.outcome?.failureText { return guestText(text) }
        return runnerDiedWithoutCleanup ? guestText("Windows stopped unexpectedly, so wait a moment before starting it again.") : nil
    }
}

extension HvfRuntimeStartOutcome {
    static let mediaAdmissionFailed = "The VM didn’t start. Check that its disk and boot settings are in their original locations, writable and not in use by another process."
    /// The VMM's `BVTPM failed: <reason>`: nothing ran, and the TPM's files are as they were.
    static let tpmFailed = "BridgeVM couldn’t open this VM’s TPM, so Windows didn’t start. Nothing in the TPM was changed. Restart your Mac and start Windows again. If that doesn’t help, restore the TPM from its recovery package in Advanced Controls."
    static let didNotStart = "BridgeVM couldn’t start the VM. Start it again. If that doesn’t help, restart your Mac."

    /// The one sentence the app and the CLI show for a start that did not launch: what happened, then what to do.
    /// The system's own error stays in the run's event log (HvfGUIStartCompletion), except an unexpected one.
    var failureText: String? {
        switch self {
        case .ownedLaunchAccepted, .observedAttachment: return nil
        case let .refused(reason): return reason
        case let .failed(stage, detail):
            switch stage {
            case .readiness: return detail
            case .preparation:
                return "BridgeVM couldn’t write to this VM’s folder. Check that its drive has free space and that you can change the folder, then start Windows again."
            case .keyAccessLocked:
                return "Your login keychain is locked, so BridgeVM can’t read this VM’s TPM key. Unlock it in Keychain Access, then start Windows again."
            case .keyAccessDenied:
                return "BridgeVM needs permission to use this VM’s TPM key. Start Windows again, enter your Mac password and choose Always Allow."
            case .keyUnusable:
                return "This VM’s TPM key is missing from your login keychain or damaged. In Advanced Controls, restore it from the VM’s TPM recovery package, or reset the TPM if you have no package."
            case .keyAccess:
                return "BridgeVM couldn’t get this VM’s TPM key from your login keychain. Check in Keychain Access that the keychain is unlocked, then start Windows again."
            case .processLaunch:
                return "BridgeVM couldn’t start the VM process. Quit and reopen BridgeVM, then try again.\n\(detail)"
            }
        }
    }
}

/// What the app can open for the user when a start failed; the sentence names it too, for the CLI.
enum HvfStartRemedy: String {
    case settings = "Open Settings…", finder = "Show in Finder", library = "Refresh Library"
    case keychain = "Open Keychain Access", advanced = "Open Advanced Controls", newVM = "New VM…"

    init?(_ stage: HvfRuntimeStartFailureStage) {
        switch stage {
        case .preparation: self = .finder
        case .keyAccess, .keyAccessLocked: self = .keychain
        case .keyUnusable: self = .advanced
        case .keyAccessDenied, .processLaunch: return nil
        case let .readiness(codes):
            switch codes.first {
            case "ram-range", "cpu-range", "share-invalid": self = .settings
            case "target-disk-empty": self = .newVM
            case "relocation-pending": self = .library
            case "start-paths": self = .advanced
            case let code? where code.hasPrefix("target-disk") || code.hasPrefix("uefi-vars"): self = .finder
            default: return nil
            }
        }
    }
}

extension HvfEngineSession {
    var startRemedy: HvfStartRemedy? {
        if case let .failed(stage, _)? = guiStartOperation?.outcome { return HvfStartRemedy(stage) }
        // Refused with nothing suspended: the disk copy for Discard changes at shutdown (HvfRollback).
        if startRefusal == guestText(HvfRuntimeStartOutcome.tpmFailed) { return .advanced }
        return startRefusal != nil && !isSuspended ? .settings : nil
    }
}

struct HvfStartRemedyButton: View {
    @ObservedObject var session: HvfEngineSession
    let library: LibraryModel
    let config: VMConfig
    let openSettings: () -> Void
    /// Nil in the VM window: Advanced Controls is in the library.
    let openAdvanced: (() -> Void)?

    var body: some View {
        if let remedy = session.startRemedy {
            Button(remedy == .advanced && openAdvanced == nil ? "Open Library" : remedy.rawValue) { open(remedy) }
                .accessibilityIdentifier("bridgevm.runtime.start-remedy")
        }
    }

    private func open(_ remedy: HvfStartRemedy) {
        switch remedy {
        case .settings: openSettings()
        case .finder: library.revealBundleInFinder(config) { NSWorkspace.shared.activateFileViewerSelecting($0) }
        case .library: library.reload(); ControlLibraryWindow.show()
        case .keychain:
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.keychainaccess") {
                NSWorkspace.shared.open(app)
            }
        case .advanced:
            if let openAdvanced { openAdvanced() } else { ControlLibraryWindow.show(config, in: library) }
        case .newVM: ControlLibraryCommands.newVM()
        }
    }
}
