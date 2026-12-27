import Foundation
struct NativeRuntimeProcessObservation: Codable, Equatable, Sendable {
    let token: String
    let processID: Int32
}
extension NativeRuntimeProcessObservation {
    init(_ identity: HvfOwnedRuntimeIdentity) {
        self.init(token: identity.token.uuidString, processID: identity.processID)
    }
}
struct NativeRuntimeExitObservation: Codable, Equatable, Sendable {
    let process: NativeRuntimeProcessObservation
    let reason: String
    let status: Int32
}
extension NativeRuntimeExitObservation {
    init(_ exit: HvfOwnedRuntimeExit) {
        let reason = switch exit.reason {
        case .exit: "exit"
        case .uncaughtSignal: "uncaughtSignal"
        case .unknown: "unknown"
        }
        self.init(process: .init(exit.identity), reason: reason, status: exit.status)
    }
}

struct NativeRuntimeSessionObservation: Codable, Equatable, Sendable {
    enum Ownership: String, Codable, Sendable {
        case owned
        case attachedObservation = "attached-observation"
        case ownedExitObserved = "owned-exit-observed"
        case notObserved = "not-observed"
    }
    enum ConfigurationMatch: String, Codable, Sendable { case same, different, unknown }
    enum GraphicsMode: String, Codable, Sendable { case basic3DOff = "basic-3d-off", experimental3D = "experimental-3d", unverified }
    enum AudioOutputStartup: String, Codable, Sendable {
        case notRequested = "not-requested"
        case requested, started, failed
    }
    let ownership: Ownership
    /// Retained connection state only; nil when there is no process observation.
    let connectionState: String?
    let acceptedConfigurationDigest: String?
    let configurationMatch: ConfigurationMatch
    let ownedProcess: NativeRuntimeProcessObservation?
    let lastOwnedExit: NativeRuntimeExitObservation?
    let graphicsMode: GraphicsMode?
    /// Primary virtio-gpu PCI device offered by the current helper, not driver or scanout state.
    var virtioGPUDevicePresent: Bool? = nil
    /// Whether the VM advertises Neptune (capset 7), not whether DXMT loaded. Nil until reported.
    var d3d11ForwardingAdvertised: Bool? = nil
    /// True while the app prepares a start (e.g. waits on a keychain prompt); omitted otherwise and by older apps.
    var pendingStart: Bool? = nil
    /// The owned runner's launch paths match its retained registration. Not a guest readiness check.
    var standardAutomationPaths: Bool? = nil
    /// True while the session holds guest input for pause or resume; omitted otherwise and by older apps.
    var paused: Bool? = nil
    /// Also keep paused true so older clients won't deliver input during the save.
    var suspending: Bool? = nil
    /// macOS reported that the volume holding this run's disk was unmounted.
    var driveDisconnected: Bool? = nil
    /// Guest Tools reached the current boot's command service. Older apps omit this observation.
    var guestServiceStarted: Bool? = nil
    /// Guest-initiated Linux sleep, distinct from a BridgeVM pause or suspend.
    var guestAsleep: Bool? = nil
    /// Only meaningful with this run token; changes on a guest reset without a new runner.
    var guestBoot: Int? = nil
    /// Last Windows greeting for this boot, not the bundled version or a service probe.
    var lastReportedGuestToolsID: String? = nil
    /// The current owned helper's output startup, not device health or evidence of playback.
    var audioOutputStartup: AudioOutputStartup? = nil
    /// A replacement failed after startup and no successful replacement has been observed since.
    var audioOutputReplacementFailed: Bool? = nil

    var canReportHelperStartup: Bool {
        ownership == .owned && ownedProcess != nil && ownedProcess != lastOwnedExit?.process
            && pendingStart != true && (connectionState == "booting" || connectionState == "connected")
    }

    var canReportAutomationPaths: Bool {
        ownership == .owned && ownedProcess != nil && ownedProcess != lastOwnedExit?.process
            && acceptedConfigurationDigest != nil && pendingStart != true && connectionState != "stopped"
    }

    var canReportPause: Bool {
        guard pendingStart != true, connectionState == "connected" || connectionState == "booting" else { return false }
        // An attachment can retain an earlier run's exit. An owned runner can exit before teardown finishes.
        return ownership == .attachedObservation || (ownership == .owned && ownedProcess != lastOwnedExit?.process)
    }
}
