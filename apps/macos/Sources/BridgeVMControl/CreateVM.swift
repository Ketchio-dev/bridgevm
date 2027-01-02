import Foundation
// MARK: - Create logic (shared helpers for creating and importing VMs)

extension VMLibrary {
    static let windowsHVFVarsBytes: UInt64 = 64 * 1024 * 1024
    static let maximumVMNameCharacters = 128
    static let maximumVMSlugBytes = 200
    /// Shown when `normalizedVMName` refuses a name that is not empty.
    static let vmNameRule = "Use 1–\(maximumVMNameCharacters) characters without control characters. If the name is long, shorten it to fit the file name limit."

    static func registrationSlug(for name: String) -> String {
        let slug = VMConfig.slugify(name)
        // Keep accepted ID spellings. A decomposed name may exceed the byte limit only in that form.
        return slug.utf8.count <= maximumVMSlugBytes ? slug : slug.precomposedStringWithCanonicalMapping
    }

    static func normalizedDisplayName(_ rawName: String) -> String? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              name.count <= maximumVMNameCharacters,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return name
    }

    static func normalizedVMName(_ rawName: String) -> String? {
        guard let name = normalizedDisplayName(rawName),
              registrationSlug(for: name).utf8.count <= maximumVMSlugBytes else { return nil }
        return name
    }

    /// Keep the suffix visible even when the original fills the character or byte limit.
    static func copyName(for source: String, usedSlugs: Set<String>) -> String {
        var prefix = String(source.prefix(maximumVMNameCharacters - " Copy".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var number = 1
        while true {
            let suffix = number == 1 ? " Copy" : " Copy \(number)"
            while !prefix.isEmpty && normalizedVMName(prefix + suffix) == nil { prefix.removeLast() }
            let name = (prefix.isEmpty ? "VM" : prefix) + suffix
            if !usedSlugs.contains(registrationSlug(for: name)) { return name }
            number += 1
        }
    }

    static func windowsHVFImportError(targetDiskPath: String, varsPath: String) -> String? {
        let fm = FileManager.default
        let targetURL = URL(fileURLWithPath: targetDiskPath).resolvingSymlinksInPath().standardizedFileURL
        let varsURL = URL(fileURLWithPath: varsPath).resolvingSymlinksInPath().standardizedFileURL
        if let backup = HvfBackupFolder(targetURL.path) { return backup.problem(extraVars: varsPath) }
        if HvfParallelsDisk.hasSeveralDisks(targetURL.path) { return HvfParallelsDisk.severalDisks }
        let parallels = HvfParallelsDisk.folder(at: targetURL.path)
        guard parallels != nil || isReadableRegularFile(targetURL.path) else {
            return "Choose a readable disk file with Windows installed. If it’s on another drive, check that the drive is connected."
        }
        let targetBytes = ((try? fm.attributesOfItem(atPath: targetURL.path)[.size] as? NSNumber)?.uint64Value) ?? 0
        guard parallels != nil || targetBytes > 0 else { return "The Windows disk is empty. Choose another disk file." }
        if let error = HvfImportedDiskFormat.detect(path: targetURL.path)?.importError { return error.description }
        if parallels == nil, isInstallerISO(targetURL.path) { return installerISORefusal }
        if varsPath.isEmpty { return nil }
        guard isReadableRegularFile(varsURL.path) else {
            return "Choose the matching UEFI variables file or leave it empty."
        }
        guard targetURL != varsURL else {
            return "Choose separate files for the Windows disk and UEFI variables."
        }
        let varsBytes = ((try? fm.attributesOfItem(atPath: varsURL.path)[.size] as? NSNumber)?.uint64Value) ?? 0
        guard varsBytes == windowsHVFVarsBytes else {
            return "The UEFI variables file must be exactly 64 MiB. Choose the one that came with this Windows disk, or leave it empty."
        }
        return nil
    }

    static let installerISORefusal = "This is a Windows installer ISO, not a disk with Windows installed. Install Windows from it instead."

    /// An ISO 9660 volume descriptor ("CD001" at byte 0x8001), as on every Windows installer ISO.
    /// Called for a readable regular file.
    static func isInstallerISO(_ path: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return false }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: 0x8001)) != nil else { return false }
        return (try? handle.read(upToCount: 5)) == Data("CD001".utf8)
    }

    /// A copy inside another VM would move with it. Its library entry can also be deleted recursively.
    static func storageLocationRefusal(_ folder: URL?, libraryRoot: URL) -> String? {
        guard let folder else { return nil }
        guard VMLibrary.isReadableDirectory(folder.path) else {
            return "The selected folder isn’t available. Reconnect the drive or choose another folder."
        }
        let selected = folder.resolvingSymlinksInPath().standardizedFileURL
        let library = libraryRoot.resolvingSymlinksInPath().standardizedFileURL
        if selected.path == library.path { return nil }
        guard let saved = try? NativeLibraryReader.snapshot(rootURL: library) else {
            return "Couldn’t read the VM library. Reconnect its drive and try again."
        }
        if VMLibrary.isSameOrDescendant(selected, of: library) || saved.records.contains(where: {
            !$0.bundlePath.isEmpty && VMLibrary.isSameOrDescendant(selected, of: URL(fileURLWithPath: $0.bundlePath))
        }) {
            return "Choose the VM library itself or a folder outside the library and other VMs."
        }
        return nil
    }

    static func reserveDestination(
        _ base: String,
        storageBase: URL,
        libraryRoot: URL = root
    ) -> (slug: String, root: URL)? {
        let baseSlug = registrationSlug(for: base)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
            try fm.createDirectory(at: storageBase, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let libraryEntries: [URL]
        do {
            libraryEntries = try fm.contentsOfDirectory(at: libraryRoot, includingPropertiesForKeys: nil)
        } catch {
            return nil
        }
        // Include every on-disk entry, not only successfully decoded VMs. A
        // corrupt or noncanonical registration must never be overwritten by a
        // newly created VM that happens to normalize to the same slug.
        let existing = Set(libraryEntries.flatMap {
            [$0.lastPathComponent, VMConfig.slugify($0.lastPathComponent)]
        })
        var slug = baseSlug
        var n = 2
        while true {
            let destination = storageBase.appendingPathComponent(slug, isDirectory: true)
            if existing.contains(slug) || fm.fileExists(atPath: destination.path) {
                slug = "\(baseSlug)-\(n)"; n += 1
                continue
            }
            do {
                try fm.createDirectory(at: destination, withIntermediateDirectories: false)
                return (slug, destination)
            } catch {
                if fm.fileExists(atPath: destination.path) {
                    slug = "\(baseSlug)-\(n)"; n += 1
                    continue
                }
                return nil
            }
        }
    }

    /// Clones on APFS (no space used, measured) and copies otherwise, with no time limit and keeping a
    /// sparse disk's holes. FileManager's copy across volumes wrote a 2 GiB file holding 4 MiB of data
    /// as 2 GiB (measured), so duplicating a VM stored on another drive wrote the disk's whole size to
    /// the library volume. `clone: false` forces the copy path, as across volumes.
    static func cloneOrCopyFile(from source: String, to destination: String, clone: Bool = true, job: VMCloneJob? = nil,
                                progress: ((Int) -> Void)? = nil) -> Bool {
        guard (try? FileManager.default.attributesOfItem(atPath: destination)) == nil else { return false }
        var flags = COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_DATA_SPARSE
        if clone { flags |= COPYFILE_CLONE }
        // Duplicate and Install Windows clean up their own reservations after checking that they still own them.
        if let job { return job.copy(from: source, to: destination, flags: copyfile_flags_t(flags), progress: progress) }
        guard copyfile(source, destination, nil, copyfile_flags_t(flags)) == 0 else {
            try? FileManager.default.removeItem(atPath: destination)
            return false
        }
        return true
    }

    static func isReadableRegularFile(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            return false
        }
        return FileManager.default.isReadableFile(atPath: url.path)
    }

    static func isReadableDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
            && FileManager.default.isReadableFile(atPath: path)
    }

    static func isSameOrDescendant(_ candidate: URL, of ancestor: URL) -> Bool {
        let candidateComponents = candidate.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let ancestorComponents = ancestor.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard candidateComponents.count >= ancestorComponents.count else { return false }
        return Array(candidateComponents.prefix(ancestorComponents.count)) == ancestorComponents
    }
}

struct CreateVMMemoryOptions {
    static let current = CreateVMMemoryOptions(hostBytes: ProcessInfo.processInfo.physicalMemory)

    let choicesMiB: [Int]
    var recommendedMiB: Int { choicesMiB.contains(6144) ? 6144 : 4096 }

    init(hostBytes: UInt64) {
        let ceilingMiB = Self.ceilingMiB(hostBytes: hostBytes)
        choicesMiB = [2048, 4096, 6144, 8192, 12288, 16384, 24576, 32768]
            .filter { $0 <= ceilingMiB }
    }

    /// Preserve 4 GiB for macOS on larger hosts and offer 4 GiB on an 8 GiB Mac.
    /// Running VMs together are measured against the same amount (ControlAppPower.sharedMemoryNotice).
    static func ceilingMiB(hostBytes: UInt64) -> Int {
        max(4096, Int(hostBytes / (1024 * 1024)) - 4096)
    }

    /// Settings offers the same range, widened so a VM's saved value stays selectable.
    func settingsRangeMiB(keeping savedMiB: Int) -> ClosedRange<Int> {
        min(choicesMiB.first!, savedMiB)...max(choicesMiB.last!, savedMiB)
    }
}
