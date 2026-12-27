import Foundation

/// An explicitly selected BridgeVM export folder, never a guess based on siblings of a disk file.
/// Only recognize the layout here. The native helper checks the staged bytes before releasing them.
struct HvfBackupFolder {
    let root: URL
    var disk: URL { root.appendingPathComponent("disk.raw") }
    var vars: URL { root.appendingPathComponent("vars.fd") }

    init?(_ path: String) {
        guard !path.isEmpty else { return nil }
        root = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        guard HvfWindowsSnapshotCommand.regularDirectory(root),
              HvfWindowsSnapshotCommand.regularFile(root.appendingPathComponent("manifest.json")),
              HvfWindowsSnapshotCommand.regularFile(disk), HvfWindowsSnapshotCommand.regularFile(vars) else { return nil }
    }

    func problem(extraVars: String) -> String? {
        guard extraVars.isEmpty else { return "This backup already includes boot settings. Clear the separate UEFI variables file to use the backup." }
        guard let size = try? vars.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size == VMLibrary.windowsHVFVarsBytes else { return "The backup needs its original 64 MiB vars.fd file. Choose another export folder." }
        guard let bytes = try? disk.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0 else {
            return "The backup’s disk is empty or unreadable. Choose another export folder."
        }
        return nil
    }
}
