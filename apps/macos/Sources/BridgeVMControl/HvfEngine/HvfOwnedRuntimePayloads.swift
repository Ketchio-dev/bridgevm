import Foundation

struct HvfOwnedRuntimeReady: Codable, Equatable, Sendable {
    let manifestSHA256: String
    let generation: UInt64
}

struct HvfOwnedRuntimeChild: Codable, Equatable, Sendable {
    let role: String
    let pid: Int32
    let generation: UInt64?
    let reason: String?
    let status: Int32?
}

struct HvfOwnedRuntimeUnconfirmed: Codable, Equatable, Sendable {
    let role: String
    let pid: Int32
    let generation: UInt64?
    let reason: String
    let mediaLeaseDisposition: String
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
