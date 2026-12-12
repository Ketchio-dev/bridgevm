import Foundation

/// Request acceptance only. Never retry on a lost reply or wait on the stop ledger.
struct NativeCLIRuntimePause: Encodable {
    let schema = "bridgevm.app-pause.v1"
    let scope = NativeRuntimeControlCodec.scope
    let vmID: String
    let operation: String
    let target: NativeRuntimeStopTarget?
    let requested: Bool
    let unavailableReason: String?

    static func run(rootURL: URL, id: String, paused: Bool) -> Self {
        let operation: NativeRuntimeControlRequest.Operation = paused ? .pause : .resume
        var target: NativeRuntimeStopTarget?
        func result(_ failure: String? = nil) -> Self {
            Self(vmID: id, operation: operation.rawValue, target: target,
                 requested: failure == nil, unavailableReason: failure)
        }
        do {
            let library = try NativeRuntimeLibraryHandle.open(rootURL: rootURL, create: false)
            let status = try NativeRuntimeClient.query(rootURL: rootURL, request: .init(
                schema: NativeRuntimeCodec.requestSchema, operation: "status", requestID: UUID().uuidString,
                library: library.identity, vmID: id, savedConfiguration: NativeCLIStatusConfiguration.read(library: library, id: id)))
            let owned = status.sessions.filter { $0.ownership == .owned }
            guard owned.count == 1, let session = owned.first, let process = session.ownedProcess,
                  session.canReportPause else {
                if status.sessions.contains(where: { $0.pendingStart == true }) { return result(NativeRuntimeStopRefused.startPending.reason) }
                if owned.count > 1 { return result("More than one run has this ID. Use the VM window in BridgeVM.") }
                return result("Only a running VM started by this app can be paused or resumed.")
            }
            let run = NativeRuntimeStopTarget(appInstanceID: status.appInstanceID, runToken: process.token, processID: process.processID)
            target = run
            let response = try NativeRuntimeControlClient.query(rootURL: rootURL, request: .init(
                schema: NativeRuntimeControlCodec.requestSchema, operation: operation, requestID: UUID().uuidString,
                library: library.identity, vmID: id, operationID: UUID().uuidString, target: run))
            if let refusal = response.refusal { return result(response.reason ?? refusal.rawValue) }
            return result()
        } catch {
            return result((error as? NativeRuntimeError)?.rawValue ?? "transportFailure")
        }
    }

    var text: String {
        if let unavailableReason {
            if target != nil && !unavailableReason.contains(" ") {
                return "BridgeVM couldn’t confirm the request. Check the VM in BridgeVM before trying again.\n"
            }
            return NativeCLIReason.sentence(unavailableReason, vmID: vmID, action: operation) + "\n"
        }
        return "\(operation == "pause" ? "Pause" : "Resume") requested for \(NativeCLITextValue.escaped(vmID)).\n"
    }
}
