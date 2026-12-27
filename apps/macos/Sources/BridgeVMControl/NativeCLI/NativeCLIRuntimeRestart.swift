import Foundation

/// Ask once for a graceful restart. Neither a lost reply nor a second CLI invocation requests a hard reset.
struct NativeCLIRuntimeRestart: Encodable {
    let schema = "bridgevm.app-restart.v1"
    let scope = "app-owned-runtime-control"
    let vmID: String
    let target: NativeRuntimeStopTarget?
    let guestBoot: Int?
    let requested: Bool?
    let unavailableReason: String?

    static func run(rootURL: URL, id: String) -> Self {
        var target: NativeRuntimeStopTarget?, boot: Int?
        func result(_ requested: Bool?, _ reason: String?) -> Self {
            Self(vmID: id, target: target, guestBoot: boot, requested: requested, unavailableReason: reason)
        }
        do {
            let cli = try NativeCLITarget(rootURL: rootURL, id: id), status = try cli.status()
            let owned = status.sessions.filter { $0.ownership == .owned }
            guard owned.count == 1, let session = owned.first, session.canReportHelperStartup,
                  let run = session.ownedProcess, let observedBoot = session.guestBoot else {
                return result(false, "Open the running VM in the current version of BridgeVM before requesting a restart.")
            }
            boot = observedBoot
            target = .init(appInstanceID: status.appInstanceID, runToken: run.token, processID: run.processID)
            let reply: NativeRuntimeReply<Bool> = try NativeRuntimeClient.query(library: cli.library,
                .restart(vmID: id, run: run, boot: observedBoot))
            return result(reply.observation == true, reply.reason)
        } catch {
            return result(target == nil ? false : nil, NativeCLITarget.reason(error))
        }
    }

    var text: String {
        if requested == nil { return "BridgeVM couldn’t confirm the restart request. Check the VM before trying again.\n" }
        if let reason = unavailableReason { return NativeCLIReason.sentence(reason, vmID: vmID, action: "restarting") + "\n" }
        return "Restart requested for \(NativeCLITextValue.escaped(vmID)). Check the VM window for prompts.\n"
    }
}
