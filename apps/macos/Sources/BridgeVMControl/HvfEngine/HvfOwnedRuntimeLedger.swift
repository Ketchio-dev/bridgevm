import Foundation

/// What the retained runner has reported about its run; it never discovers processes.
struct HvfOwnedRuntimeLedger {
    let identity: HvfOwnedRuntimeIdentity
    let manifestSHA256: String
    private(set) var ready = false
    private(set) var initialHelper: HvfOwnedRuntimeChild?
    private(set) var complete: HvfOwnedRuntimeComplete?
    var stopOperationID: UUID?
    private var sequence: UInt64 = 0
    private var helper: HvfOwnedRuntimeChild?
    private var swtpm: HvfOwnedRuntimeChild?
    var helperRunning: Bool { helper != nil }
    var liveHelperGeneration: UInt64? { helper?.generation }

    init(identity: HvfOwnedRuntimeIdentity, manifestSHA256: String) {
        self.identity = identity; self.manifestSHA256 = manifestSHA256
    }

    /// Takes only this run's next event. A `complete` releases the VM, so it must answer this app's stop, if any,
    /// and leave no child it reported running.
    mutating func accept(_ event: HvfOwnedRuntimeEvent) throws {
        guard event.runToken == identity.token.uuidString.lowercased(), event.runnerPID == identity.processID,
              complete == nil, event.sequence == sequence + 1 else { throw HvfOwnedRuntimeProtocolError.invalidEvent }
        switch event.kind {
        case "ready":
            guard event.ready?.manifestSHA256 == manifestSHA256 else { throw HvfOwnedRuntimeProtocolError.invalidEvent }
            ready = true
        case "childStarted":
            if event.child?.role == "helper" {
                helper = event.child
                if initialHelper == nil { initialHelper = helper }
            } else { swtpm = event.child }
        case "childReaped":
            if helper?.pid == event.child?.pid { helper = nil }
            if swtpm?.pid == event.child?.pid { swtpm = nil }
        case "complete":
            guard let value = event.complete, helper == nil, swtpm == nil,
                  value.operationID == nil || value.operationID == stopOperationID?.uuidString.lowercased() else {
                throw HvfOwnedRuntimeProtocolError.invalidEvent
            }
            complete = value
        default: break
        }
        sequence = event.sequence
    }
}
