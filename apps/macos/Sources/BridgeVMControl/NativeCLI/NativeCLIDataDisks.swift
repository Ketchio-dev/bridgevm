import Foundation

/// Saved data disks, independent of the VM’s system disk and snapshot list.
struct NativeCLIDataDisks: Encodable {
    struct Disk: Encodable {
        let id: String
        let bytes: UInt64?
    }

    let schema = "bridgevm.app-data-disks.v1"
    let vmID: String
    /// For terminal text only; not in JSON.
    var libraryPath = VMLibrary.root.path
    var disks: [Disk]?
    var diskID: String?
    var outputPath: String?
    var unavailableReason: String?
    var cancelSignal: Int32?
    let complete: Bool

    private enum CodingKeys: String, CodingKey {
        case schema, vmID, disks, diskID, outputPath, unavailableReason, cancelSignal, complete
    }

    var exitStatus: Int32 { cancelSignal.map { 128 + $0 } ?? (complete ? 0 : 1) }
    var text: String {
        if let unavailableReason {
            return NativeCLIReason.namingLibrary(unavailableReason, vmID: vmID, libraryPath: libraryPath) + "\n"
        }
        if let outputPath { return "Exported data disk to \(NativeCLITextValue.quoted(outputPath)).\n" }
        guard let disks, !disks.isEmpty else { return "No data disks configured.\n" }
        return "Configured data disks (not live attachments):\n" + disks.map {
            "\($0.id)\t" + ($0.bytes.map { "\($0) bytes" } ?? "unavailable") + "\n"
        }.joined()
    }

    private static func context(_ root: URL, _ id: String) throws -> HvfLibraryLaunchContext {
        let saved = try NativeLibraryReader.readConfig(rootURL: root, id: id)
        guard saved.backendKind == "hvf-engine", saved.installPending != true,
              !VMRelocationJournal.isPending(saved, rootURL: root), saved.bundlePath.hasPrefix("/") else {
            throw NativeCLIError.unavailable("Check the VM’s installation and storage in BridgeVM first.")
        }
        return .init(config: saved, rootURL: root)
    }

    static func list(rootURL: URL, id: String) -> Self {
        do {
            let vm = try context(rootURL, id).config
            let disks = HvfDataDisks.names(vm.dataDisks).map { name in
                let url = HvfDataDisks.url(name, bundlePath: vm.bundlePath)
                let readable = HvfWindowsSnapshotCommand.canonical(url) && HvfWindowsSnapshotCommand.regularFile(url)
                return Disk(id: name, bytes: readable ? HvfDataDisks.bytes(url) : nil)
            }
            return Self(vmID: id, disks: disks, complete: true)
        } catch {
            return Self(vmID: id, libraryPath: rootURL.path, unavailableReason: error.localizedDescription, complete: false)
        }
    }

    static func export(rootURL: URL, id: String, diskID: String, to folder: URL,
                       repoRoot: URL = HvfEngineSession.defaultRepoRoot()) -> Self {
        do {
            let context = try context(rootURL, id), vm = context.config
            guard HvfDataDisks.names(vm.dataDisks).contains(diskID) else {
                throw NativeCLIError.unavailable("Choose a configured disk ID from data-disk-list.")
            }
            let source = HvfDataDisks.url(diskID, bundlePath: vm.bundlePath)
            guard let identity = HvfDataDisks.removal(at: source), identity != .forget else {
                throw NativeCLIError.unavailable(HvfDataDisks.unavailable)
            }
            let helper = try HvfWindowsSnapshotCommand.helper(in: repoRoot)
            let media = HvfMediaLeaseSession.finalMediaPaths(vm)
            // Don't race the app's Move, Delete or Start. The copy helper separately leases the data disk.
            guard let lease = try? HvfMediaLeaseSession(executable: helper, disk: media.disk, vars: media.vars) else {
                throw NativeCLIError.unavailable("Shut down the VM and check its drive before exporting a data disk.")
            }
            defer { lease.abort() }
            guard !HvfSuspend.isSuspended(bundlePath: vm.bundlePath), VMLibrary.isCurrentRegistration(vm, rootURL: rootURL) else {
                throw NativeCLIError.unavailable("Check the saved VM and shut it down before exporting a data disk.")
            }
            let output = try HvfSavedSnapshotExport.copyDataDisk(source, identity: identity, to: folder, context: context, helper: helper) {
                guard VMLibrary.isCurrentRegistration(vm, rootURL: rootURL) else {
                    throw NativeCLIError.unavailable("The VM changed during export. Check data-disk-list and try again.")
                }
                try lease.finish()
            }
            return Self(vmID: id, diskID: diskID, outputPath: output.path, complete: true)
        } catch let cancel as HvfHelperProcess.Cancelled {
            return Self(vmID: id, diskID: diskID, unavailableReason: "Data disk export canceled.", cancelSignal: cancel.signal, complete: false)
        } catch {
            let reason = error is NativeCLIError ? error.localizedDescription : HvfSavedSnapshotExport.message(for: error, dataDisk: true)
            return Self(vmID: id, libraryPath: rootURL.path, diskID: diskID, unavailableReason: reason, complete: false)
        }
    }
}
