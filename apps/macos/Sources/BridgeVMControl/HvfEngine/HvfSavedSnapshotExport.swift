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

    /// Export the powered-off pair directly. The native helper selects the current generation
    /// under the same lease as snapshot creation; no local snapshot is created or replaced.
    static func copyCurrent(_ plan: HvfWindowsSnapshotCommand.Plan, to folder: URL,
                            context: HvfLibraryLaunchContext, reservation: HvfRuntimeMutationReservation) throws -> URL {
        func check() throws {
            try reservation.checkEffect()
            guard !VMRelocationJournal.isPending(context.config, rootURL: context.rootURL),
                  VMLibrary.isCurrentRegistration(context.config, rootURL: context.rootURL) else {
                throw Refusal(message: HvfEngineSession.refreshStorage)
            }
        }
        return try publish(plan.disk, to: folder, context: context, current: true) { copy in
            try check()
            _ = try HvfWindowsSnapshotCommand.invoke(plan.executable, ["export", plan.disk.path, plan.vars.path, copy.path, plan.vmID])
            try check()
            return copy
        }
    }

    /// Publish only a completed copy under a new name on the selected drive.
    private static func publish(_ source: URL, to folder: URL, context: HvfLibraryLaunchContext,
                                current: Bool = false, prepare: (URL) throws -> URL) throws -> URL {
        let files = FileManager.default
        let parent = folder.resolvingSymlinksInPath().standardizedFileURL
        guard folder.isFileURL, HvfWindowsSnapshotCommand.regularDirectory(parent) else {
            throw Refusal(message: "Choose an existing folder on a connected drive, then export again.")
        }
        if let reason = destinationRefusal(parent, context: context) { throw Refusal(message: reason) }
        // Before the space check, which would count them.
        HvfCopyWorkFolder.removeAbandoned(.export, in: parent)
        if current {
            if HvfImportSpace.tooLittleForSystemExport(context.config, into: parent) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        } else if source.hasDirectoryPath {
            if let reason = HvfImportSpace.refusal(copying: source, into: parent, moving: false, available: HvfImportSpace.available) {
                throw Refusal(message: reason)
            }
        } else if HvfImportSpace.tooLittle(disk: source, into: parent, available: HvfImportSpace.available) {
            throw CocoaError(.fileWriteOutOfSpace)
        }

        // Keep the helper's own staging in a private sibling so cancel also removes partial copies.
        if HvfHelperProcess.cancelHandle?.isCancelled == true { throw HvfHelperProcess.Cancelled(signal: SIGTERM) }
        let work = try HvfCopyWorkFolder(.export, in: parent)
        defer { withExtendedLifetime(work) {} }
        let copy = try prepare(work.url.appendingPathComponent("copy", isDirectory: true))
        guard work.owned else { throw CocoaError(.fileWriteUnknown) }
        let id = context.config.slug
        if HvfHelperProcess.cancelHandle?.isCancelled == true { throw HvfHelperProcess.Cancelled(signal: SIGTERM) }

        // Use the stable folder ID, not the editable display name. Number repeat exports like Finder;
        // moveItem refuses a destination that appears between choosing the name and publication.
        let name = current ? "\(id)-backup" : "\(id)-\(source.lastPathComponent)"
        let output = HvfGuestFiles.freeURL(name, in: parent)
        try files.moveItem(at: copy, to: output)
        do { try VMRegistrationWriter.syncParentDirectory(parent) } catch {
            throw Refusal(message: "“\(output.lastPathComponent)” was created, but the drive couldn’t confirm the save. Check the backup before relying on it.")
        }
        return output
    }

    static func message(for error: Error, dataDisk: Bool = false, current: Bool = false) -> String {
        if let refusal = error as? Refusal { return refusal.message }
        let detail = error.localizedDescription
        if !current, detail.contains("does not match the hash") || detail.contains("unusable snapshot manifest") {
            return "The saved snapshot failed verification. Choose another snapshot to export."
        }
        if detail.contains("No space left on device") || (error as? CocoaError)?.code == .fileWriteOutOfSpace {
            return "Free up space on the drive you’re exporting to or choose another drive."
        }
        if dataDisk { return "Couldn’t export the data disk. Check that it isn’t in use and choose a writable folder with enough free space." }
        if current {
            return HvfWindowsSnapshotModel.knownMessage(for: error, operation: .create)?
                .replacingOccurrences(of: "creating a snapshot", with: "exporting the system disk")
                ?? "Couldn’t export the system disk. Check the VM’s drive and choose a writable destination with enough free space."
        }
        return "Couldn’t export this snapshot. Verify it and choose a writable folder with enough free space."
    }
}

/// The hidden folder an export or a data disk import copies into before publishing. It stays locked
/// while this object lives, so a folder that can be locked was left by a crash or a force quit.
final class HvfCopyWorkFolder: Sendable {
    enum Kind: String { case dataDiskImport = ".bridgevm-import-", export = ".bridgevm-export-" }

    let url: URL
    private let identity: NativeRuntimeFileIdentity
    private let descriptor: Int32
    var owned: Bool { NativeRuntimeFileIdentity(directoryAt: url.path) == identity }

    init(_ kind: Kind, in directory: URL) throws {
        // Another process's cleanup can lock and remove the folder before it is locked here: take a new one then.
        for _ in 0..<5 {
            let url = directory.appendingPathComponent(kind.rawValue + UUID().uuidString, isDirectory: true)
            guard mkdir(url.path, S_IRWXU) == 0 else { throw DurableFile.posixError() }
            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 {
                if errno == ENOENT { continue }
                let error = DurableFile.posixError()
                rmdir(url.path)
                throw error
            }
            // A drive without locks can still be copied to: no cleanup can lock, and so remove, anything there.
            let busy = flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
            guard !busy, let identity = NativeRuntimeFileIdentity(directoryAt: url.path) else { close(fd); continue }
            self.url = url; self.identity = identity; descriptor = fd
            return
        }
        throw CocoaError(.fileWriteUnknown)
    }

    deinit {
        if let path = currentPath { try? FileManager.default.removeItem(atPath: path) }
        close(descriptor)
    }

    /// The user can rename or move the folder they chose during a long copy. The copy then fails, and
    /// without following it the hidden partial copy would stay in the renamed folder.
    private var currentPath: String? {
        if owned { return url.path }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
        let path = String(cString: buffer)
        guard (path as NSString).lastPathComponent == url.lastPathComponent,
              NativeRuntimeFileIdentity(directoryAt: path) == identity else { return nil }
        return path
    }

    /// Best effort: whatever can't be shown to be abandoned stays.
    static func removeAbandoned(_ kind: Kind, in directory: URL) {
        guard HvfWindowsSnapshotCommand.canonical(directory), let path = realpath(directory.path, nil) else { return }
        defer { free(path) }
        let parent = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { return }
        defer { close(parent) }
        // On a network drive the copy may be running on another Mac, whose lock and helper may not be visible here.
        var volume = statfs()
        guard fstatfs(parent, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: String(cString: path))) ?? []
        where name.hasPrefix(kind.rawValue) {
            let id = String(name.dropFirst(kind.rawValue.count))
            if UUID(uuidString: id)?.uuidString == id { removeIfAbandoned(name, in: parent, path: String(cString: path)) }
        }
    }

    private static func removeIfAbandoned(_ name: String, in parent: Int32, path: String) {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var opened = stat(), current = stat()
        guard fstat(fd, &opened) == 0, opened.st_uid == geteuid(), flock(fd, LOCK_EX | LOCK_NB) == 0,
              // The helper outlives a crashed app without its lock, but names the folder in its arguments.
              // pgrep exits with 1 only when it looked and found no such process.
              Shell.run("/usr/bin/pgrep", ["-f", Shell.eregEscape(name)]).code == 1,
              fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == opened.st_dev, current.st_ino == opened.st_ino else { return }
        // Removes links themselves, never what they point at.
        try? FileManager.default.removeItem(atPath: path + "/" + name)
    }
}
