import Foundation

/// A live save can outlast the caller. Submit exactly once and only poll the returned ticket.
struct NativeCLILiveSnapshot: Encodable {
    let schema = "bridgevm.app-snapshot-live.v1"
    let vmID: String
    let complete: Bool
    var snapshotID: String?
    var warning: String?
    var unavailableReason: String?

    static func run(rootURL: URL, id: String, name: String?) -> Self {
        func refused(_ reason: String) -> Self { Self(vmID: id, complete: false, unavailableReason: reason) }
        let uncertain = "Couldn’t confirm the live snapshot. Check snapshot-list before trying again."
        var sent = false
        do {
            let target = try NativeCLITarget(rootURL: rootURL, id: id)
            let owned = try target.status().sessions.filter { $0.ownership == .owned }
            guard owned.count == 1, let run = owned.first?.ownedProcess else {
                return refused("Start this VM in BridgeVM before taking a live snapshot.")
            }
            sent = true
            let reply: NativeRuntimeReply<NativeLiveSnapshot> = try NativeRuntimeClient.query(
                library: target.library, .liveSnapshot(vmID: id, run: run, name: name))
            guard let ticket = reply.observation?.ticket else { return refused(reply.reason ?? uncertain) }
            let (saved, failure) = NativeCLIWaiter.wait(seconds: 1800, pause: { Thread.sleep(forTimeInterval: 0.5) }, query: {
                try NativeRuntimeClient.query(library: target.library, .liveSnapshotStatus(vmID: id, ticket: ticket),
                                              as: NativeRuntimeReply<NativeLiveSnapshot>.self)
            }, ended: { observation in
                guard observation.ticket == ticket else { return .failure(.init(reason: uncertain)) }
                if let error = observation.failure { return .failure(.init(reason: error)) }
                return observation.snapshotID == nil ? nil : .success(())
            })
            guard let saved, saved.ticket == ticket else { return refused(uncertain) }
            if let reason = saved.failure { return refused(reason) }
            guard failure == nil, let snapshotID = saved.snapshotID else { return refused(uncertain) }
            return Self(vmID: id, complete: true, snapshotID: snapshotID, warning: saved.warning)
        } catch {
            return refused(sent ? uncertain : "Open BridgeVM with this VM’s library and try again.")
        }
    }

    func text(libraryPath: String) -> String {
        if let unavailableReason {
            return NativeCLIReason.namingLibrary(unavailableReason, vmID: vmID, libraryPath: libraryPath) + "\n"
        }
        return "Live snapshot saved: \(snapshotID ?? "")\n" + (warning.map { "Warning: \($0)\n" } ?? "")
    }
}
