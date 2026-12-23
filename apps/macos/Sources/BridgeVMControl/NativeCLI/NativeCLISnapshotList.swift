import Foundation

/// Saved metadata only. The presence of a manifest or memory file does not verify a snapshot.
struct NativeCLISnapshotList: Encodable {
    struct Snapshot: Encodable {
        let id: String
        let date: String
        let live: Bool
        let name: String?
    }

    let schema = "bridgevm.app-snapshot-list.v1"
    let scope = "saved-snapshots"
    let vmID: String
    let complete: Bool
    let snapshots: [Snapshot]

    init(rootURL: URL, id: String) {
        vmID = id.precomposedStringWithCanonicalMapping
        do {
            let saved = try NativeLibraryReader.readConfig(rootURL: rootURL, id: id)
            let engine = try NativeCLISnapshotAdmission.engine(saved, rootURL: rootURL)
            // Same managed pair as create/restore, but listing needs no helper, lease or shutdown.
            guard let bundle = HvfDiskGrow.bundle(config: engine),
                  [engine.targetDiskPath, engine.uefiVarsPath].allSatisfy({ path in
                      let url = URL(fileURLWithPath: path)
                      return HvfWindowsSnapshotCommand.canonical(url) && HvfWindowsSnapshotCommand.regularFile(url)
                  }) else { throw NativeCLIError.unavailable("Missing or unsafe Windows disk or boot settings.") }
            snapshots = try HvfWindowsSnapshotStore.inventory(bundle: bundle).map {
                Snapshot(id: $0.id, date: $0.date.ISO8601Format(), live: $0.live, name: $0.name)
            }
            complete = true
        } catch {
            snapshots = []
            complete = false
        }
    }

    var text: String {
        guard complete else { return "Cannot list snapshots. Check the VM and its storage in BridgeVM.\n" }
        var lines = ["Saved snapshots for \(NativeCLITextValue.escaped(vmID)) (not verified):"]
        if snapshots.isEmpty { lines.append("No snapshots yet.") }
        for snapshot in snapshots {
            let name = snapshot.name.map { " " + NativeCLITextValue.quoted($0) } ?? ""
            let live = snapshot.live ? " (with memory)" : ""
            lines.append("\(snapshot.date) \(NativeCLITextValue.escaped(snapshot.id))\(live)\(name)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
