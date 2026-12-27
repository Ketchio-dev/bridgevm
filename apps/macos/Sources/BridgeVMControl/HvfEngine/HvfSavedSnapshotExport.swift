import Darwin
import Foundation

enum HvfSavedSnapshotExport {
    static let scope = "Export copies the saved system disk and boot settings, not RAM, TPM state or data disks."

    private struct Refusal: Error { let message: String }

    /// Deleting a VM removes its entire library entry, even when the disk lives elsewhere.
    /// A backup inside another VM would be moved or removed along with it, too.
    static func destinationRefusal(_ output: URL, context: HvfLibraryLaunchContext) -> String? {
        let outside = "Choose a folder outside all VMs and their library entries so the backup stays separate."
        let registration = context.rootURL.appendingPathComponent(context.config.slug)
        guard !LibraryDeletionPathReference.mayReference(output.path, removedEntry: registration),
              !LibraryDeletionPathReference.mayReference(output.path, removedEntry: URL(fileURLWithPath: context.config.bundlePath)) else {
            return outside
        }
        guard let saved = try? NativeLibraryReader.snapshot(rootURL: context.rootURL) else {
            return "Couldn’t check the VM library. Reconnect its drive and try again."
        }
        for record in saved.records where record.id != context.config.slug {
            let entry = URL(fileURLWithPath: record.configPath).deletingLastPathComponent()
            let bundle = URL(fileURLWithPath: record.bundlePath)
            if LibraryDeletionPathReference.mayReference(output.path, removedEntry: entry)
                || (!record.bundlePath.isEmpty && FileManager.default.fileExists(atPath: bundle.path)
                    && LibraryDeletionPathReference.mayReference(output.path, removedEntry: bundle)) {
                return outside
            }
        }
        return nil
    }

    /// `source` is the selected, validated snapshot. Never give the helper a user's backup as its
    /// destination: export-saved can replace one belonging to the same VM, even after a long copy.
    static func copy(_ source: URL, to folder: URL, context: HvfLibraryLaunchContext, helper: URL) throws -> URL {
        try publish(source, to: folder, context: context) { copy in
            _ = try HvfWindowsSnapshotCommand.invoke(helper, ["export-saved", source.path, copy.path, context.config.slug])
            return copy
        }
    }

    static func copyDataDisk(_ source: URL, identity: HvfDataDisks.Removal, to folder: URL,
                             context: HvfLibraryLaunchContext, helper: URL,
                             beforePublish: () throws -> Void = {}) throws -> URL {
        guard HvfWindowsSnapshotCommand.regularFile(source), HvfWindowsSnapshotCommand.canonical(source),
              HvfDataDisks.removal(at: source) == identity else { throw Refusal(message: HvfDataDisks.unavailable) }
        return try publish(source, to: folder, context: context) { copy in
            _ = try HvfWindowsSnapshotCommand.invoke(helper, ["export-data", source.path, copy.path])
            guard HvfDataDisks.removal(at: source) == identity else { throw Refusal(message: HvfDataDisks.unavailable) }
            try beforePublish()
            return copy.appendingPathComponent("disk.raw")
        }
    }

    /// Both exports publish only a completed copy under a new name on the selected drive.
    private static func publish(_ source: URL, to folder: URL, context: HvfLibraryLaunchContext,
                                prepare: (URL) throws -> URL) throws -> URL {
        let files = FileManager.default
        let parent = folder.resolvingSymlinksInPath().standardizedFileURL
        guard folder.isFileURL, HvfWindowsSnapshotCommand.regularDirectory(parent) else {
            throw Refusal(message: "Choose an existing folder on a connected drive, then export again.")
        }
        if let reason = destinationRefusal(parent, context: context) { throw Refusal(message: reason) }
        if source.hasDirectoryPath {
            if let reason = HvfImportSpace.refusal(copying: source, into: parent, moving: false, available: HvfImportSpace.available) {
                throw Refusal(message: reason)
            }
        } else if HvfImportSpace.tooLittle(disk: source, into: parent, available: HvfImportSpace.available) {
            throw CocoaError(.fileWriteOutOfSpace)
        }

        // Keep the helper's own staging in a private sibling so cancel also removes partial copies.
        if HvfHelperProcess.cancelHandle?.isCancelled == true { throw HvfHelperProcess.Cancelled(signal: SIGTERM) }
        let work = parent.appendingPathComponent(".bridgevm-export-" + UUID().uuidString, isDirectory: true)
        guard mkdir(work.path, S_IRWXU) == 0 else { throw DurableFile.posixError() }
        guard let owned = NativeRuntimeFileIdentity(directoryAt: work.path) else { throw CocoaError(.fileWriteUnknown) }
        defer { if NativeRuntimeFileIdentity(directoryAt: work.path) == owned { try? files.removeItem(at: work) } }
        let copy = try prepare(work.appendingPathComponent("copy", isDirectory: true))
        guard NativeRuntimeFileIdentity(directoryAt: work.path) == owned else { throw CocoaError(.fileWriteUnknown) }
        let id = context.config.slug
        if HvfHelperProcess.cancelHandle?.isCancelled == true { throw HvfHelperProcess.Cancelled(signal: SIGTERM) }

        // Use the stable folder ID, not the editable display name. Number repeat exports like Finder;
        // moveItem refuses a destination that appears between choosing the name and publication.
        let output = HvfGuestFiles.freeURL("\(id)-\(source.lastPathComponent)", in: parent)
        try files.moveItem(at: copy, to: output)
        do { try VMRegistrationWriter.syncParentDirectory(parent) } catch {
            throw Refusal(message: "“\(output.lastPathComponent)” was created, but the drive couldn’t confirm the save. Check the backup before relying on it.")
        }
        return output
    }

    static func message(for error: Error, dataDisk: Bool = false) -> String {
        if let refusal = error as? Refusal { return refusal.message }
        let detail = error.localizedDescription
        if detail.contains("does not match the hash") || detail.contains("unusable snapshot manifest") {
            return "The saved snapshot failed verification. Choose another snapshot to export."
        }
        if detail.contains("No space left on device") || (error as? CocoaError)?.code == .fileWriteOutOfSpace {
            return "Free up space on the drive you’re exporting to or choose another drive."
        }
        if dataDisk { return "Couldn’t export the data disk. Check that it isn’t in use and choose a writable folder with enough free space." }
        return "Couldn’t export this snapshot. Verify it and choose a writable folder with enough free space."
    }
}
