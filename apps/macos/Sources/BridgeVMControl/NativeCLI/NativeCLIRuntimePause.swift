import Foundation

/// Request acceptance only. Never retry on a lost reply.
struct NativeCLIRuntimePause: Encodable {
    let schema = "bridgevm.app-pause.v1"
    let scope = "app-owned-runtime-control"
    let vmID: String
    let operation: String
    let target: NativeRuntimeStopTarget?
    /// Omitted when the control exchange failed and the app may have acted.
    let requested: Bool?
    let unavailableReason: String?

    static func run(rootURL: URL, id: String, operation: NativeRuntimeCall.Pause) -> Self {
        var target: NativeRuntimeStopTarget?
        func result(requested: Bool?, reason: String? = nil) -> Self {
            Self(vmID: id, operation: operation.rawValue, target: target,
                 requested: requested, unavailableReason: reason)
        }
        do {
            let cli = try NativeCLITarget(rootURL: rootURL, id: id), status = try cli.status()
            let owned = status.sessions.filter { $0.ownership == .owned }
            guard owned.count == 1, let session = owned.first, let process = session.ownedProcess,
                  session.canReportPause else {
                if status.sessions.contains(where: { $0.pendingStart == true }) {
                    return result(requested: false, reason: NativeRuntimeStopRefused.startPending.reason)
                }
                if owned.count > 1 {
                    return result(requested: false, reason: "More than one run has this ID. Use the VM window in BridgeVM.")
                }
                return result(requested: false, reason: "Only a running VM started by this app can be paused, resumed or suspended.")
            }
            let run = NativeRuntimeStopTarget(appInstanceID: status.appInstanceID, runToken: process.token, processID: process.processID)
            target = run
            let reply = try NativeRuntimeClient.query(library: cli.library, .pause(vmID: id, run: process, operation),
                                                      as: NativeRuntimeReply<Bool>.self)
            return result(requested: reply.observation == true, reason: reply.reason)
        } catch {
            return result(requested: target == nil ? false : nil,
                          reason: NativeCLITarget.reason(error))
        }
    }

    func text(libraryPath: String) -> String {
        if requested == nil {
            return "BridgeVM couldn’t confirm the request. Check the VM in BridgeVM before trying again.\n"
        }
        if let unavailableReason {
            return NativeCLIReason.sentence(unavailableReason, vmID: vmID, action: operation, libraryPath: libraryPath) + "\n"
        }
        return "\(operation.capitalized) requested for \(NativeCLITextValue.escaped(vmID)).\n"
    }
}
