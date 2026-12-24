import Foundation

/// The schema selects one operation. Keep the original resources wire format; never infer
/// which preference to change from the presence of an optional field.
struct NativeRuntimeSettingsRequest: Codable, Equatable, Sendable {
    enum Operation: String, Codable, Sendable {
        case resources = "bridgevm.app-set-resources-request.v1"
        case network = "bridgevm.app-set-network-request.v1"
        case durableDiskWrites = "bridgevm.app-set-durable-disk-writes-request.v1"
        case autoStart = "bridgevm.app-set-auto-start-request.v1"
        case resolution = "bridgevm.app-set-resolution-request.v1"
        case commandKey = "bridgevm.app-set-command-key-request.v1"
        case retina = "bridgevm.app-set-retina-request.v1"
        case hardwareCursor = "bridgevm.app-set-hardware-cursor-request.v1"

        var responseSchema: String {
            switch self {
            case .resources: return "bridgevm.app-set-resources-response.v1"
            case .network: return "bridgevm.app-set-network-response.v1"
            case .durableDiskWrites: return "bridgevm.app-set-durable-disk-writes-response.v1"
            case .autoStart: return "bridgevm.app-set-auto-start-response.v1"
            case .resolution: return "bridgevm.app-set-resolution-response.v1"
            case .commandKey: return "bridgevm.app-set-command-key-response.v1"
            case .retina: return "bridgevm.app-set-retina-response.v1"
            case .hardwareCursor: return "bridgevm.app-set-hardware-cursor-response.v1"
            }
        }
    }
    let schema: Operation
    let requestID: String
    let library: NativeRuntimeLibraryIdentity
    let appInstanceID: String
    let vmID: String
    let savedDigest: String
    let cpuCount, memoryMiB: Int?
    let networkEnabled, durableDiskWritesEnabled, startWithBridgeVM: Bool?
    /// Only an explicit "auto" clears the saved override. A missing operand is never a choice.
    let guestResolution: String?
    let commandKeyMode: String?
    let retinaEnabled, hardwareCursorEnabled: Bool?
}

struct NativeRuntimeSettingsResponse: Codable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case saved, unchanged, hostResourceLimit, ownerChanged, modelUnavailable, configurationChanged
        case unsupportedTarget, busy, suspended, mediaUnavailable, pendingSetting, saveRefused, unconfirmed
    }
    let schema: String
    let requestID: String
    let appInstanceID: String
    let vmID: String
    let outcome: Outcome
}
