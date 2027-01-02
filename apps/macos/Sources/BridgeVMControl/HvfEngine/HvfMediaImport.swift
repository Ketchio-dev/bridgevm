import Foundation

/// File identity, size and modification time across a long operation.
/// Match the native RAW importer's SourceState: permission or access-time changes are harmless.
struct HvfMediaFileVersion: Codable, Equatable, Sendable {
    let device: dev_t, inode: ino_t, size: off_t
    let modifiedSeconds: Int, modifiedNanoseconds: Int

    init?(resolving path: String) {
        self.init(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
    }

    init?(_ path: String) {
        var info = stat()
        guard path.hasPrefix("/"), !path.utf8.contains(0), !(path as NSString).pathComponents.contains(".."),
              lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev; inode = info.st_ino; size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec; modifiedNanoseconds = info.st_mtimespec.tv_nsec
    }
}

/// Import a disk and its boot settings into a private workspace before publishing either.
enum HvfMediaImport {
    /// The helper's whole sentence (SOURCE_CHANGED in snapshot_pair/files.rs) when another app wrote to the
    /// source during the copy, which would otherwise mix old and new blocks.
    static let sourceChanged = "The source disk changed during the import, so shut down its VM and try again."

    static func isSourceChanged(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "BridgeVM.MediaImport" && error.localizedDescription == sourceChanged
    }

    /// `converting` sees the format and the percent converted for a disk container.
    static func copy(
        disk: String, vars: String, toDisk: URL, toVars: URL,
        helper: URL, fileManager: FileManager = .default,
        available: (URL) -> Int64? = HvfImportSpace.available,
        linux: Bool = false,
        converting: @escaping (HvfImportedDiskFormat, Int) -> Void = { _, _ in }
    ) throws {
        let backup = HvfBackupFolder(disk)
        if let problem = backup?.problem(extraVars: vars) { throw FirstRunImport.ValidationError.media(problem) }
        let parallels = backup == nil ? HvfParallelsDisk.folder(at: disk) : nil
        let disk = backup?.disk.path ?? parallels?.path ?? disk
        // A folder we can't list is not an empty disk: we can't check if another VM has it open.
        let sources: [String]
        if let backup { sources = [backup.disk.path, backup.vars.path] }
        else if let parallels { sources = try HvfParallelsDisk.files(in: parallels).map(\.path) }
        else { sources = [disk] }
        if sources.contains(where: HvfMediaSourceHolder.othersHaveOpen) { throw HvfMediaSourceHolder.InUse() }
        let directory = toDisk.deletingLastPathComponent()
        let source = URL(fileURLWithPath: disk).resolvingSymlinksInPath()
        let limit = try? directory.resourceValues(forKeys: [.volumeMaximumFileSizeKey]).volumeMaximumFileSize
        if HvfImportSpace.exceedsFileLimit(source, limit: limit) { throw HvfImportSpace.FileTooLarge() }
        if HvfImportSpace.tooLittle(disk: source, into: directory, available: available) {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let workspace = try fileManager.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: toDisk.deletingLastPathComponent(), create: true)
        defer { try? fileManager.removeItem(at: workspace) }
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: workspace.path)
        let copiedDisk = workspace.appendingPathComponent("disk.raw")
        let copiedVars = workspace.appendingPathComponent("vars.fd")
        func invoke(_ arguments: [String], progress: ((Int) -> Void)? = nil) throws {
            do { try HvfMediaImportHelper.invoke(helper, arguments: arguments, progress: progress) } catch where isSourceChanged(error) {
                throw FirstRunImport.ValidationError.media(sourceChanged)
            }
        }
        func convert(_ format: HvfImportedDiskFormat, source: String) throws {
            converting(format, 0)
            try invoke(["convert-to-raw", source, copiedDisk.path]) { converting(format, $0) }
        }

        if let backup {
            let selected = workspace.appendingPathComponent("selected.snapshot", isDirectory: true)
            try HvfMediaImportHelper.invoke(helper, arguments: ["export-saved", backup.root.path, selected.path, "import"])
            try fileManager.moveItem(at: selected.appendingPathComponent("disk.raw"), to: copiedDisk)
            try fileManager.moveItem(at: selected.appendingPathComponent("vars.fd"), to: copiedVars)
        } else if let format = HvfImportedDiskFormat.detect(path: disk), format != .vhd {
            // The converter watches the disk, but unlike a RAW pair it doesn't own the boot settings.
            let variables = vars.isEmpty ? nil : URL(fileURLWithPath: vars)
            let before = variables.flatMap { HvfMediaFileVersion($0.resolvingSymlinksInPath().path) }
            try convert(format, source: disk)
            if let variables {
                let changed = FirstRunImport.ValidationError.media(
                    "The UEFI variables file changed during import. Shut down the source VM and import the matching files again.")
                // Copy the resolved file, never a link back into the original VM.
                let file = variables.resolvingSymlinksInPath()
                guard let before, before.size == VMLibrary.windowsHVFVarsBytes,
                      HvfMediaFileVersion(file.path) == before else { throw changed }
                // Copy the firmware bytes, not Finder’s Locked flag. Even a canceled import
                // needs to be able to remove its private copy.
                let flags = copyfile_flags_t(COPYFILE_DATA | COPYFILE_DATA_SPARSE | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC)
                guard copyfile(file.path, copiedVars.path, nil, flags) == 0 else { throw DurableFile.posixError() }
                guard HvfMediaFileVersion(variables.resolvingSymlinksInPath().path) == before,
                      HvfMediaFileVersion(copiedVars.path)?.size == before.size else { throw changed }
            }
        } else {
            // Older BridgeVM imports saved a whole fixed VHD as the VM's RAW disk.
            // A restore may have selected a newer disk and vars behind the original paths.
            let selected = workspace.appendingPathComponent("selected.snapshot", isDirectory: true)
            let arguments = vars.isEmpty ? ["import-disk", disk, selected.path]
                : ["create", disk, vars, selected.path, "import"]
            try invoke(arguments)
            let selectedDisk = selected.appendingPathComponent("disk.raw")
            if let format = HvfImportedDiskFormat.detect(path: selectedDisk.path), format == .vhd || format == .nonFixedVHD {
                try convert(format, source: selectedDisk.path)
            } else {
                try fileManager.moveItem(at: selectedDisk, to: copiedDisk)
            }
            let pairedVars = selected.appendingPathComponent("vars.fd")
            if !vars.isEmpty || fileManager.fileExists(atPath: pairedVars.path) {
                try fileManager.moveItem(at: pairedVars, to: copiedVars)
            }
        }
        // Managed disks bring their selected vars. Seed only an unmanaged private copy.
        if vars.isEmpty && !fileManager.fileExists(atPath: copiedVars.path) {
            if linux {
                try HvfLinuxGuest.writeEmptyVars(to: copiedVars)
            } else {
                try HvfWindowsBootSeed.writeBundledSeed(to: copiedVars.path)
                do {
                    try HvfWindowsBootSeed.seedFile(varsPath: copiedVars.path, diskPath: copiedDisk.path)
                } catch HvfWindowsBootSeed.SeedError.gptUnreadable {
                    try HvfWindowsImportNotice.write(nextTo: toVars)
                } catch HvfWindowsBootSeed.SeedError.espNotFound {
                    try HvfWindowsImportNotice.write(nextTo: toVars)
                }
            }
        }
        // A cancel just after the last helper finished still leaves nothing behind.
        if HvfHelperProcess.cancelHandle?.isCancelled == true { throw HvfHelperProcess.Cancelled(signal: SIGTERM) }
        let members = [(copiedDisk, toDisk), (copiedVars, toVars)]
        // A clone keeps the source's mode (read-only media would block Start), so each member becomes
        // 0600 in the private workspace, never via the library path. Existing targets fail; the caller rolls back.
        for (member, target) in members {
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: member.path)
            try fileManager.moveItem(atPath: member.path, toPath: target.path)
        }
    }
}

/// Whether the drive that will hold the imported disk lacks the room for it, checked before the copy: it
/// used to run for as long as the copy took, fill the drive to the last byte (pausing VMs running from
/// it), and only then fail. The copy stays sparse, so it needs about the bytes the source holds, not
/// its size, except on a drive without holes (exFAT); a RAW disk cloned on its own APFS volume needs none.
enum HvfImportSpace {
    /// Left free after the copy, so the drive is not filled to the last byte.
    static let margin: Int64 = 1 << 30

    static func available(_ directory: URL) -> Int64? {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                             .volumeAvailableCapacityKey])
        guard let values, let free = values.volumeAvailableCapacity.map(Int64.init) else { return nil }
        // The important-usage figure adds what macOS can purge, but is 0 on some drives with room.
        return max(free, values.volumeAvailableCapacityForImportantUsage ?? 0)
    }

    /// Setup's working space is an estimate, not the space needed to create the sparse disk.
    static func windowsSetupNotice(_ location: URL, available: (URL) -> Int64?) -> String? {
        let recommended: Int64 = 20_000_000_000
        if let free = available(location), free < recommended {
            let drive = HvfVMDrive.name(of: location).map { "“\($0)”" } ?? "the selected drive"
            return "Windows Setup may need about 20 GB free on \(drive). Free up space or change Location in Advanced settings."
        }
        if let free = available(FileManager.default.temporaryDirectory), free < recommended {
            return "Windows Setup may need about 20 GB free on your Mac’s startup disk. Free up space before installing."
        }
        return nil
    }

    /// A new blank disk is a hole on APFS, but truncating a file on HFS+ or exFAT allocates the entire disk.
    static func blankDiskRefusal(gib: Int, into directory: URL) -> String? {
        guard let volume = try? directory.resourceValues(forKeys: [.volumeSupportsSparseFilesKey, .volumeNameKey,
                                                                   .volumeMaximumFileSizeKey]) else { return nil }
        let bytes = Int64(gib) << 30
        let name = volume.volumeName ?? directory.lastPathComponent
        if let limit = volume.volumeMaximumFileSize, limit > 0, bytes > limit {
            return "“\(name)” can’t hold a \(gib) GiB disk file. Choose an APFS drive."
        }
        guard volume.volumeSupportsSparseFiles == false, tooLittle(bytes, into: directory, available: available) else { return nil }
        return "“\(name)” needs space for the entire \(gib) GiB disk. Choose a smaller disk or another drive."
    }

    struct FileTooLarge: Error {}

    /// Compare the logical RAW length, not allocated blocks or a compressed container’s size.
    /// After a restore only the native selector knows which generation will be copied.
    static func exceedsFileLimit(_ disk: URL, limit: Int?) -> Bool {
        guard let limit, limit > 0,
              let size = try? disk.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit,
              HvfImportedDiskFormat.detect(path: disk.path) == nil,
              let siblings = try? FileManager.default.contentsOfDirectory(atPath: disk.deletingLastPathComponent().path)
        else { return false }
        return !siblings.contains { $0.hasPrefix(".bridgevm-pair-") }
    }

    /// The logical disk may only be a placeholder after Restore. Count the selected generation.
    static func tooLittleForSystemExport(_ config: VMConfig, into directory: URL) -> Bool {
        let bundle = URL(fileURLWithPath: config.bundlePath)
        let target = try? directory.resourceValues(forKeys: [.volumeSupportsSparseFilesKey, .volumeSupportsFileCloningKey])
        if target?.volumeSupportsFileCloning == true,
           let source = try? bundle.resourceValues(forKeys: [.volumeIdentifierKey]), sameVolume(source, directory) { return false }
        guard let usage = LibraryDiskUsage.read(config) else { return false }
        let bytes = target?.volumeSupportsSparseFiles == false ? usage.capacity : usage.allocated
        guard let free = available(directory) else { return false }
        return bytes > UInt64(max(0, free - margin))
    }

    static func tooLittle(disk: URL, into directory: URL, available: (URL) -> Int64?) -> Bool {
        if let folder = HvfParallelsDisk.folder(at: disk.path) {
            guard let files = try? HvfParallelsDisk.files(in: folder) else { return false }
            let held = files.reduce(0) {
                $0 + ((try? $1.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
            }
            return tooLittle(Int64(held), into: directory, available: available)
        }
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .totalFileSizeKey, .volumeIdentifierKey]
        let target = try? directory.resourceValues(forKeys: [.volumeSupportsSparseFilesKey, .volumeSupportsFileCloningKey])
        guard let source = try? disk.resolvingSymlinksInPath().resourceValues(forKeys: keys),
              let held = target?.volumeSupportsSparseFiles == false ? source.totalFileSize : source.totalFileAllocatedSize
        else { return false }
        if sameVolume(source, directory), target?.volumeSupportsFileCloning != false,
           HvfImportedDiskFormat.detect(path: disk.path) == nil { return false }
        return tooLittle(Int64(held), into: directory, available: available)
    }

    /// Duplicate and Move to another drive copy the bundle, its disks and any included snapshots (an APFS
    /// clone can't cross volumes), and ended the same way. The copy keeps holes only where that drive can
    /// hold them. On one volume Move renames and Duplicate clones where the drive can, and need none.
    /// Returns why the drive can't take the copy.
    static func refusal(copying bundle: URL, into directory: URL, moving: Bool, skippingSnapshots: Bool = false,
                        available: (URL) -> Int64?) -> String? {
        let target = try? directory.resourceValues(forKeys: [.volumeNameKey, .volumeSupportsSparseFilesKey,
                                                             .volumeSupportsFileCloningKey, .volumeMaximumFileSizeKey])
        guard let source = try? bundle.resourceValues(forKeys: [.volumeIdentifierKey]),
              !sameVolume(source, directory) || !moving && target?.volumeSupportsFileCloning == false,
              let files = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: nil) else { return nil }
        let name = target?.volumeName ?? directory.lastPathComponent
        let sparse = target?.volumeSupportsSparseFiles != false
        var bytes: Int64 = 0, largest = 0
        for case let file as URL in files {
            // By place in the bundle: the enumerator may spell the path differently (/private/var for /var).
            if skippingSnapshots, files.level == 2, file.path.hasSuffix("/metadata/snapshots") { files.skipDescendants(); continue }
            let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .totalFileSizeKey])
            largest = max(largest, values?.totalFileSize ?? 0)
            bytes += Int64((sparse ? values?.totalFileAllocatedSize : values?.totalFileSize) ?? 0)
        }
        if let limit = target?.volumeMaximumFileSize, limit > 0, largest > limit {
            return "“\(name)” can’t hold files over \((limit + 1) >> 30) GB, and a file in this VM’s folder is larger. Choose a drive formatted as APFS."
        }
        guard tooLittle(bytes, into: directory, available: available) else { return nil }
        return "“\(name)” doesn’t have enough free space for " + (moving ? "this VM. Free up space, or choose another drive."
            : "a copy of this VM. Free up space, then try again.")
    }

    private static func sameVolume(_ source: URLResourceValues, _ directory: URL) -> Bool {
        let target = try? directory.resourceValues(forKeys: [.volumeIdentifierKey])
        return source.volumeIdentifier.map { $0.isEqual(target?.volumeIdentifier) } ?? false
    }

    private static func tooLittle(_ bytes: Int64, into directory: URL, available: (URL) -> Int64?) -> Bool {
        guard let free = available(directory) else { return false }
        return bytes + margin > free
    }
}
