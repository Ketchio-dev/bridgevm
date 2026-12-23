import Foundation

/// Bound to the owner and saved configuration observed before the request. No launch spec.
struct NativeRuntimeResourcesRequest: Codable, Equatable, Sendable {
    static let schemaID = "bridgevm.app-set-resources-request.v1"
    let schema: String
    let requestID: String
    let library: NativeRuntimeLibraryIdentity
    let appInstanceID: String
    let vmID: String
    let savedDigest: String
    let cpuCount: Int
    let memoryMiB: Int
}

struct NativeRuntimeResourcesResponse: Codable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case saved, unchanged, hostResourceLimit, ownerChanged, modelUnavailable, configurationChanged
        case unsupportedTarget, busy, suspended, mediaUnavailable, saveRefused, unconfirmed
    }
    static let schemaID = "bridgevm.app-set-resources-response.v1"
    let schema: String
    let requestID: String
    let appInstanceID: String
    let vmID: String
    let outcome: Outcome
}
