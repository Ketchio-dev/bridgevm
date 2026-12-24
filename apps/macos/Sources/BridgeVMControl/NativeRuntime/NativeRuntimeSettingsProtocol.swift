import Foundation

/// One saved setting and its requested value. `name` gives the `set-<name>` command, its `--<name>` flag
/// and its result schema.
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

    var name: String {
        switch self {
        case .resources: return "resources"
        case .toggle(let toggle, _): return toggle.rawValue
        case .resolution: return "resolution"
        case .commandKey: return "command-key"
        }
    }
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
