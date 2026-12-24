import Foundation

// The frames between the app and its hvf-runner (runners/hvf-runner/src/owned_protocol.rs). Fields the app does not
// use are not decoded.

struct HvfOwnedRuntimeHello: Codable, Sendable {
    var schemaVersion = 1
    var kind = "hello"
    let runToken: String
    var sequence: UInt64 = 0
    let manifestSHA256: String
    let keyHex: String?
}

struct HvfOwnedRuntimeStop: Codable, Sendable {
    var schemaVersion = 1
    var kind = "stop"
    let runToken: String
    var sequence: UInt64 = 1
    let operationID: String
}

struct HvfOwnedRuntimeEvent: Codable, Equatable, Sendable {
    let kind: String
    let runToken: String
    let runnerPID: Int32
    let sequence: UInt64
    let ready: HvfOwnedRuntimeReady?
    let child: HvfOwnedRuntimeChild?
    let complete: HvfOwnedRuntimeComplete?
}

struct HvfOwnedRuntimeReady: Codable, Equatable, Sendable {
    let manifestSHA256: String
}

struct HvfOwnedRuntimeChild: Codable, Equatable, Sendable {
    let role: String
    let pid: Int32
    let generation: UInt64?
}

struct HvfOwnedRuntimeRoleSummary: Codable, Equatable, Sendable {
    let spawnedCount: UInt64
    let reapedCount: UInt64
    let last: HvfOwnedRuntimeChild?
}

struct HvfOwnedRuntimeComplete: Codable, Equatable, Sendable {
    let operationID: String?
    let cause: String
    let outcome: String
    let failureCode: String?
    let helper: HvfOwnedRuntimeRoleSummary
    let swtpm: HvfOwnedRuntimeRoleSummary
    let mediaLeaseDisposition: String
    let runtimeDirectoryDisposition: String
    /// A failure code, a failed outcome, a child left running or a kept runtime directory, whatever the runner names it.
    var failed: Bool {
        failureCode != nil || outcome == "failed" || runtimeDirectoryDisposition == "removeFailed"
            || helper.spawnedCount != helper.reapedCount || swtpm.spawnedCount != swtpm.reapedCount
    }
}

enum HvfOwnedRuntimeProtocolError: Error {
    case invalidFrame, invalidEvent, channelClosed, ioFailure
}
