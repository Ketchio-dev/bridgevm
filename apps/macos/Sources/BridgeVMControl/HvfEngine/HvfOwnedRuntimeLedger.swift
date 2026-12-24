/// What the retained runner has said about its run. It speaks over a private pipe and only reports
/// COMPLETE once its children are gone, so its word is taken as it is.
struct HvfOwnedRuntimeLedger {
    let manifestSHA256: String
    private(set) var ready = false
    private(set) var initialHelper: HvfOwnedRuntimeChild?
    private(set) var liveHelperGeneration: UInt64?
    private(set) var complete: HvfOwnedRuntimeComplete?
    var helperRunning: Bool { liveHelperGeneration != nil }

    init(manifestSHA256: String) { self.manifestSHA256 = manifestSHA256 }

    mutating func accept(_ event: HvfOwnedRuntimeEvent) {
        switch event.kind {
        case "ready": ready = true
        case "childStarted" where event.child?.role == "helper":
            liveHelperGeneration = event.child?.generation
            if initialHelper == nil { initialHelper = event.child }
        case "childReaped" where event.child?.role == "helper": liveHelperGeneration = nil
        case "complete": complete = event.complete
        default: break // swtpm, stopAck and whatever a newer runner adds
        }
    }
}
