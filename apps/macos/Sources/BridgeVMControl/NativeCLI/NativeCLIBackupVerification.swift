import Foundation

/// The exported pair stands alone. Don't read a library, assume a VM ID or print manifest text.
struct NativeCLIBackupVerification: Encodable {
    let schema = "bridgevm.app-backup-verify.v1"
    let complete: Bool
    let unavailableReason: String?
    var cancelSignal: Int32?
    var exitStatus: Int32 { cancelSignal.map { 128 + $0 } ?? (complete ? 0 : 1) }

    var text: String {
        if let unavailableReason { return unavailableReason + "\n" }
        return "The system disk and boot settings match the backup manifest. This does not prove who created the backup or whether it will boot.\n"
    }

    static func check(_ folder: URL, repoRoot: URL = HvfEngineSession.defaultRepoRoot()) -> Self {
        typealias Command = HvfWindowsSnapshotCommand
        guard Command.regularDirectory(folder) else {
            return .init(complete: false, unavailableReason: "Choose the exported backup folder, not a file or link.")
        }
        do {
            let helper = try Command.helper(in: repoRoot)
            _ = try Command.invoke(helper, ["verify", folder.path])
            return .init(complete: true, unavailableReason: nil)
        } catch let cancel as HvfHelperProcess.Cancelled {
            return .init(complete: false, unavailableReason: "Backup check canceled.", cancelSignal: cancel.signal)
        } catch {
            let message: String
            if error.localizedDescription.contains("does not match the hash") {
                message = "The backup doesn’t match its manifest. Check another copy before importing."
            } else if (error as NSError).code == Command.Failure.helperMissing.rawValue {
                message = "The backup checker is missing. Reinstall BridgeVM and try again."
            } else {
                message = "Couldn’t verify the backup. Check that manifest.json, disk.raw and vars.fd are together and readable, or try another copy."
            }
            return .init(complete: false, unavailableReason: message)
        }
    }
}
