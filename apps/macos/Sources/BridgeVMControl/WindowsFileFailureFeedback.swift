import Foundation

/// Presentation never exposes error type names, paths or implementation details.
/// Keep both the reflected error and Foundation's description in diagnostics.
enum WindowsFileFailureFeedback {
    static let preparation = "BridgeVM couldn’t write the files for Windows Setup to this VM’s folder. Check that its drive is connected and that you can change the folder, then choose Try Again. If it fails again, reinstall BridgeVM."
    static let setupMustRestart = "BridgeVM couldn’t save the Windows installation. Check that the VM’s drive is connected and has free space, then choose Try Again to start Setup over."
    static let finalization = "Windows is installed, but BridgeVM couldn’t save it to this VM. Check that the VM’s drive is connected and has free space, then choose Try Again."
    static let recovery = "BridgeVM couldn’t finish saving an interrupted Windows installation. Don’t delete the VM’s files. Check that its drive is connected and that you can change its folder, then choose Try Again."
    static let importing = "BridgeVM couldn’t copy the disk. Check that its drive and the drive for the new VM are connected and that you can open the disk file, then import again."
    static let publication = "Couldn’t add the VM to your library. Check that the library folder is writable and has enough free space."
    static let unsynced = "BridgeVM kept the VM files but could not confirm the save. Check your library for the saved VM before creating another."
    /// The disk import helper's out-of-space sentence (disk_import.rs, snapshot_pair.rs): matched, never shown.
    private static let helperOutOfSpace = "No space left on device. Free space on the destination volume and try again."
    private static let importingOutOfSpace = "There isn’t enough free space to copy the disk. Free up space on the new VM’s drive, or choose another Location in Advanced settings, then import again."
    static let reinstall = "A part of BridgeVM is missing or damaged. Reinstall BridgeVM; your VMs stay."
    private static let importingInUse = "Shut down the VM that uses this disk, then import again."

    static func diagnostic(_ stage: String, _ error: Error) -> String {
        "Windows file operation failed [\(stage)]: \(String(reflecting: error)); \(error.localizedDescription)"
    }

    static func isImportOutOfSpace(_ error: Error) -> Bool {
        let ns = error as NSError
        return isOutOfSpace(error) || ns.domain == "BridgeVM.MediaImport" && ns.localizedDescription == helperOutOfSpace
    }

    /// By code: macOS writes the sentence in the Mac's language.
    static func isOutOfSpace(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.Code.fileWriteOutOfSpace.rawValue
            || ns.domain == NSPOSIXErrorDomain && [ENOSPC, EDQUOT].contains(Int32(ns.code))
            || (ns.userInfo[NSUnderlyingErrorKey] as? Error).map(isOutOfSpace) == true
    }

    static func importRemedy(for error: Error) -> String? {
        if let error = error as? CocoaError, error.code == .executableNotLoadable {
            return reinstall
        }
        if error is HvfImportSpace.FileTooLarge {
            return "This disk is larger than the new drive’s file size limit. In Advanced settings, choose a Location on an APFS drive, then import again."
        }
        if isImportOutOfSpace(error) { return importingOutOfSpace }
        if error is HvfMediaSourceHolder.InUse { return importingInUse }
        // The helper's writer-lease refusal (snapshot_pair.rs writer_refusal), also matched by the snapshot UI.
        let ns = error as NSError
        if ns.domain == "BridgeVM.MediaImport", ns.localizedDescription.contains("media is in use by a running VM") {
            return importingInUse
        }
        return nil
    }

    static func reportImport(_ stage: String, _ error: Error) -> String {
        report(stage, error, sentence: importRemedy(for: error) ?? importing)
    }

    static func report(_ stage: String, _ error: Error, sentence: String) -> String {
        NSLog("%@", diagnostic(stage, error))
        let ns = error as NSError
        guard ns.domain == "BridgeVM.MediaImport" else { return sentence }
        let detail = ns.localizedDescription
        switch detail {
        case helperOutOfSpace: return importingOutOfSpace
        case _ where detail.contains("does not match the hash recorded in the manifest") || detail.contains("unusable snapshot manifest"):
            return "The backup’s disk or boot settings failed verification. Choose an intact BridgeVM export folder."
        // These converter sentences contain fixed guidance. Match the entire sentence
        // before using it in the app, since other helper output can contain file paths.
        case "Choose a QCOW2, VDI, VHD, VHDX, VMDK, or Parallels disk to convert.",
             "This QCOW2 uses unsupported compression. Export it as RAW from the original VM app and import the copy.",
             "This QCOW2 disk is encrypted. Export a decrypted disk with qemu-img and import the result.",
             "This disk depends on a backing file. Export a standalone disk from the original VM app and import the copy.",
             "This QCOW2 stores data in a separate file. Export a standalone disk with qemu-img and import the result.",
             "This QCOW2 uses a layout BridgeVM can’t read yet. Convert it with qemu-img convert -O qcow2 in Terminal, then import the converted disk.",
             "This QCOW2 is still in use or was closed unexpectedly. Shut down the source VM cleanly and try again.",
             "This QCOW2 is marked as corrupt. Run qemu-img check on a duplicate and import the repaired disk.",
             "This VHDX has pending changes. Attach it in Windows, detach it cleanly, then try again.",
             "This disk depends on a parent disk. Export a standalone copy from the original VM app, then import that copy.",
             "Windows on this disk expects 4 KB disk sectors, which BridgeVM can’t provide yet, so choose a different disk.",
             "This Parallels disk is still in use or was closed unexpectedly. Shut down Windows in Parallels Desktop and try again.",
             "This Parallels disk is encrypted. Turn off encryption for the VM in Parallels Desktop and import it again.",
             "This Parallels disk keeps part of its data in another folder. Make a full clone of the VM in Parallels Desktop and import the clone.",
             "Choose a disk with a virtual size of 16 TiB or less.":
            return detail
        case _ where detail.hasPrefix("This disk uses an unsupported feature ("):
            return "This disk uses an unsupported feature. Export it as RAW from the original VM app and import the copy."
        case _ where detail.hasPrefix("The disk image is damaged ("):
            return "The disk image is damaged. Check it in the original VM app and try again."
        default:
            return sentence
        }
    }
}
