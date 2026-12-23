import Foundation
struct NativeRuntimeProcessObservation: Codable, Equatable, Sendable {
    let token: String
    let processID: Int32
}
struct NativeRuntimeExitObservation: Codable, Equatable, Sendable {
    let process: NativeRuntimeProcessObservation
    let reason: String
    let status: Int32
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
    let ownership: Ownership
    /// Retained connection state only; nil when there is no process observation.
    let connectionState: String?
    let acceptedConfigurationDigest: String?
    let configurationMatch: ConfigurationMatch
    let ownedProcess: NativeRuntimeProcessObservation?
    let lastOwnedExit: NativeRuntimeExitObservation?
    let graphicsMode: GraphicsMode?
    /// Whether the VM advertises Neptune (capset 7), not whether DXMT loaded. Nil until reported.
    var d3d11ForwardingAdvertised: Bool? = nil
    /// True while the app prepares a start (e.g. waits on a keychain prompt); omitted otherwise and by older apps.
    var pendingStart: Bool? = nil
    /// True while the session holds guest input for pause or resume; omitted otherwise and by older apps.
    var paused: Bool? = nil
    /// Also keep paused true so older clients won't deliver input during the save.
    var suspending: Bool? = nil
    /// Guest Tools reached the current boot's command service. Older apps omit this observation.
    var guestServiceStarted: Bool? = nil

    var canReportPause: Bool {
        guard pendingStart != true, connectionState == "connected" || connectionState == "booting" else { return false }
        // An attachment can retain an earlier run's exit. An owned runner can exit before teardown finishes.
        return ownership == .attachedObservation || (ownership == .owned && ownedProcess != lastOwnedExit?.process)
    }
}
