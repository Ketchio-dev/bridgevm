import Darwin
import Foundation

/// What `bridgevm app` asks the running app, one per connection.
enum NativeRuntimeCall: Codable, Sendable {
    enum Pause: String, Codable, Sendable { case pause, resume, suspend }
    enum Install: String, Codable, Sendable { case install, installStatus, installCancel }

    /// Answered with `NativeRuntimeResponse`. The digest is of the saved configuration the CLI read.
    case status(vmID: String, savedDigest: String?)
    /// The CLI repeats a start and a stop until they end: the app starts once per operation, and stops a run once.
    /// A start names the app it was first sent to: one opened later cannot know whether it already ran.
    /// Answered with `NativeRuntimeReply<NativeRuntimeStartObservation>` and `<NativeRuntimeStopObservation>`.
    case start(vmID: String, operationID: UUID, appInstanceID: String)
    /// `force` ends the VM; without it the app waits for the guest to shut down.
    case stop(vmID: String, run: NativeRuntimeProcessObservation, force: Bool)
    /// Never repeated. Answered with `NativeRuntimeReply<Bool>`.
    case pause(vmID: String, run: NativeRuntimeProcessObservation, Pause)
    /// Submit once; only a separate read can follow the ticket returned by this owner.
    case liveSnapshot(vmID: String, run: NativeRuntimeProcessObservation, name: String?)
    case liveSnapshotStatus(vmID: String, ticket: UUID)
    /// Request a graceful restart of the observed guest boot once. Never reset.
    case restart(vmID: String, run: NativeRuntimeProcessObservation, boot: Int)
    /// Answered with `NativeInstallResponse`.
    case install(vmID: String, Install)
    /// Answered with `NativeRuntimeSettingOutcome`. The app refuses if the configuration the CLI read has changed since.
    case set(vmID: String, savedDigest: String, setting: NativeRuntimeSetting)

    /// It names a folder in the library.
    var vmID: String {
        switch self {
        case let .status(id, _), let .start(id, _, _), let .stop(id, _, _), let .pause(id, _, _), let .install(id, _),
             let .liveSnapshot(id, _, _), let .liveSnapshotStatus(id, _), let .restart(id, _, _), let .set(id, _, _): return id
        }
    }
}

struct NativeLiveSnapshot: Codable, Sendable {
    let ticket: UUID
    var snapshotID: String?
    var warning: String?
    var failure: String?
}

struct NativeRuntimeSavedConfiguration: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case present, missing, unreadable }
    let state: State
    let digest: String?
}

struct NativeRuntimeResponse: Codable, Equatable, Sendable {
    static let schema = "bridgevm.app-runtime.v1"
    static let scope = "app-observation"
    let appInstanceID: String
    let observedAt: Double
    let sessions: [NativeRuntimeSessionObservation]
}

/// `reason` is the sentence the CLI prints when the app refused.
struct NativeRuntimeReply<Observation: Codable & Sendable>: Codable, Sendable {
    var observation: Observation? = nil
    var reason: String? = nil
}

struct NativeRuntimeStartObservation: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case preparing, awaitingStartup, started, failed }
    let phase: Phase
    var target: NativeRuntimeProcessObservation? = nil
    var helperPID: Int32? = nil
    /// The start path's own error sentence (the text the app shows), when the start failed.
    var failure: String? = nil
}

struct NativeRuntimeStopTarget: Codable, Equatable, Sendable {
    let appInstanceID: String
    let runToken: String
    let processID: Int32
}

/// A stop the app or the CLI will not do, with the sentence the CLI prints.
struct NativeRuntimeStopRefused: Error, Equatable, Sendable {
    let reason: String
    static let modelUnavailable = Self(reason: "The app's VM library is not open yet; open the library window and try again.")
    static let targetUnavailable = Self(reason: "This VM is not running in the app; check `bridgevm app status`.")
    static let startPending = Self(reason: "BridgeVM is still preparing to start this VM. Wait until it starts, then try again.")
    static let ambiguousTarget = Self(reason: "The app keeps more than one run of this VM; shut it down from the app's VM window.")
    static let unsupportedRuntime = Self(reason: "The app only observes this VM and cannot stop it; shut it down from the app's VM window.")
    static let stopInProgress = Self(reason: "Another stop of this VM is in progress; wait for it to finish.")
    static let notOwned = Self(reason: "The app no longer owns this run; check `bridgevm app status`.")
}

/// The one stop-failure type, shared by the run controller and the CLI.
enum NativeRuntimeStopFailure: String, Codable, Sendable {
    case deadlineExceeded, runnerExitedWithoutComplete, cleanupFailed
}

struct NativeRuntimeStopObservation: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case guestGrace, cancelling, awaitingRunnerExit, completed, unconfirmed }
    let operationID: String
    let phase: Phase
    let acceptedUptime: Double
    let deadlineUptime: Double
    let runnerExit: NativeRuntimeExitObservation?
    let failure: NativeRuntimeStopFailure?

    init(operationID: String, phase: Phase, acceptedUptime: Double, deadlineUptime: Double,
         runnerExit: NativeRuntimeExitObservation?, failure: NativeRuntimeStopFailure?) {
        self.operationID = operationID; self.phase = phase; self.acceptedUptime = acceptedUptime
        self.deadlineUptime = deadlineUptime; self.runnerExit = runnerExit; self.failure = failure
    }

    init(_ value: HvfOwnedStopObservation) {
        self.init(operationID: value.operationID.uuidString, phase: value.phase, acceptedUptime: value.acceptedUptime,
                  deadlineUptime: value.deadlineUptime, runnerExit: value.runnerExit.map(NativeRuntimeExitObservation.init),
                  failure: value.failure)
    }
}

struct NativeInstallResponse: Codable, Equatable, Sendable {
    enum Disposition: String, Codable, Sendable { case accepted, existing, status, cancelAccepted, refused }
    let disposition: Disposition
    var observation: NativeInstallObservation? = nil
    var refusal: NativeInstallRefusal? = nil
}

enum NativeInstallRefusal: String, Codable, Error, Sendable {
    case modelUnavailable, targetUnavailable, configurationChanged, unsupportedTarget, busy, cancellationUnavailable
}

struct NativeInstallObservation: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        case validating, preparingSource, installing, finalizing
        case recovering, cancelling, done, failed, cancelled
    }
    let operationID: String
    let phase: Phase
    let sessionRunning: Bool
    let canCancel: Bool
    let logTail: [String]
    let failure: String?
    var editionIndex: Int? = nil
    var editionName: String? = nil
    var elapsedSeconds: Int? = nil
    var sourceActivity: String? = nil
}

/// One saved setting and its requested value.
enum NativeRuntimeSetting: Codable, Equatable, Sendable {
    enum Toggle: String, Codable, CaseIterable, Sendable {
        case network, durableDiskWrites = "durable-disk-writes", autoStart = "auto-start", retina
        case hardwareCursor = "hardware-cursor"
        case nestedVirtualization = "nested-virtualization"
    }
    case resources(cpuCount: Int, memoryMiB: Int)
    case toggle(Toggle, Bool)
    /// "auto" clears the saved override.
    case resolution(String)
    case commandKey(String)
    case portForwards(String?)
    case name(String)
    /// Nil detaches the installer, even if its drive is offline.
    case installerISO(String?, inspected: InstallerFile? = nil)

    /// The CLI inspects the image before sending the save. Don't attach a replacement at the same path.
    struct InstallerFile: Codable, Equatable, Sendable {
        let device: dev_t, inode: ino_t, size: off_t
        let modifiedSeconds: Int, modifiedNanoseconds: Int

        init?(_ path: String) {
            var info = stat()
            guard path.hasPrefix("/"), !path.utf8.contains(0), !(path as NSString).pathComponents.contains(".."),
                  lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = info.st_dev; inode = info.st_ino; size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec; modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }
}

enum NativeRuntimeSettingOutcome: String, Codable, Sendable {
    case saved, unchanged, hostResourceLimit, modelUnavailable, configurationChanged
    case unsupportedTarget, busy, suspended, mediaUnavailable, invalidInstallerISO, pendingSetting, saveRefused, unconfirmed
}

enum NativeRuntimeError: String, Error, LocalizedError, Sendable {
    case ownerUnavailable, ownerBusy, invalidEndpoint, libraryChanged, peerRejected
    case timedOut, invalidMessage, snapshotUnavailable, transportFailure
    /// The startup screen shows this sentence; the CLI's --json output and the launch log keep `rawValue`.
    var errorDescription: String? {
        switch self {
        case .ownerBusy: return "BridgeVM is already open with this VM library. Switch to that BridgeVM window."
        case .libraryChanged: return "The VM library folder was moved or replaced. Quit and reopen BridgeVM."
        case .timedOut: return "BridgeVM didn’t answer in time. Try again."
        case .ownerUnavailable, .invalidEndpoint, .peerRejected, .invalidMessage, .snapshotUnavailable, .transportFailure:
            return "BridgeVM couldn’t open the VM library. Quit and reopen BridgeVM."
        }
    }
}
