import Foundation

/// One saved setting and its requested value.
enum NativeRuntimeSetting: Codable, Equatable, Sendable {
    enum Toggle: String, Codable, CaseIterable, Sendable {
        case network, durableDiskWrites = "durable-disk-writes", autoStart = "auto-start", retina
        case hardwareCursor = "hardware-cursor"
    }
    case resources(cpuCount: Int, memoryMiB: Int)
    case toggle(Toggle, Bool)
    /// "auto" clears the saved override.
    case resolution(String)
    case commandKey(String)
}

struct NativeRuntimeSettingsRequest: Codable, Sendable {
    static let requestSchema = "bridgevm.app-set-request.v2"
    var schema = requestSchema
    let library: NativeRuntimeLibraryIdentity
    let appInstanceID: String
    let vmID: String
    /// The configuration the client read; the app refuses if it has changed since.
    let savedDigest: String
    let setting: NativeRuntimeSetting
}

struct NativeRuntimeSettingsResponse: Codable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case saved, unchanged, hostResourceLimit, ownerChanged, modelUnavailable, configurationChanged
        case unsupportedTarget, busy, suspended, mediaUnavailable, pendingSetting, saveRefused, unconfirmed
    }
    let outcome: Outcome
}
