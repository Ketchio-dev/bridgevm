import Foundation

/// Saved metadata only. The presence of a manifest or memory file does not verify a snapshot.
struct NativeCLISnapshotList: Encodable {
    struct Snapshot: Encodable {
        let id: String
        let date: String
        let live: Bool
        let name: String?
        let savedCPUCount, savedMemoryMiB: Int?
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
            guard let bundle = HvfDiskGrow.bundle(config: engine) else {
                throw NativeCLIError.unavailable("Missing VM folder.")
            }
            let entries = try HvfWindowsSnapshotStore.inventory(bundle: bundle)
            // A readable saved pair can be verified and exported even after loss of the current pair.
            // With no entries, distinguish a healthy empty library from missing storage as before.
            if entries.isEmpty { _ = try NativeCLISnapshotAdmission.managedBundle(engine) }
            snapshots = entries.map {
                Snapshot(id: $0.id, date: $0.date.ISO8601Format(), live: $0.live, name: $0.name,
                         savedCPUCount: $0.hardware?.cpus, savedMemoryMiB: $0.hardware?.memoryMiB)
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
            var live = snapshot.live ? " (with memory)" : ""
            if let cpus = snapshot.savedCPUCount, let mib = snapshot.savedMemoryMiB {
                live = " (with memory, \(VMResourceLimits.cpuText(cpus)), \(mib) MiB)"
            }
            lines.append("\(snapshot.date) \(NativeCLITextValue.escaped(snapshot.id))\(live)\(name)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
