import Foundation

/// What a failed Create says when the user can do something about it.
enum CreateFailure {
    static let isoUnreadable = "BridgeVM can’t read the Windows ISO. Reconnect its drive, or choose the ISO again."
    static let isoChanged = "The Windows ISO changed during setup. Choose the ISO again and check the edition before creating the VM."
    static let isoCopy = "BridgeVM couldn’t copy the Windows ISO into the VM’s folder. Check that both drives are still connected and that there’s enough free space."

    static func folder(_ base: URL) -> String {
        "BridgeVM couldn’t make the VM’s folder in “\(base.path)”. Check that the drive is connected and that you can save files there."
    }

    /// A cross-volume copy or a Finder-locked ISO needs its size free plus 1 GiB. An APFS clone does not.
    static func isoSpace(iso: String, destination: URL) -> String? {
        var source = stat(), folder = stat(), target = statfs()
        guard stat(iso, &source) == 0, stat(destination.path, &folder) == 0,
              statfs(destination.path, &target) == 0 else { return nil }
        let canClone = source.st_dev == folder.st_dev && source.st_flags & UInt32(UF_IMMUTABLE) == 0
        return isoSpace(isoBytes: UInt64(max(source.st_size, 0)), canClone: canClone,
                        freeBytes: UInt64(target.f_bavail) * UInt64(target.f_bsize),
                        volume: (try? destination.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? destination.path)
    }

    static func isoSpace(isoBytes: UInt64, canClone: Bool, freeBytes: UInt64, volume: String) -> String? {
        guard !canClone, freeBytes < isoBytes + (1 << 30) else { return nil }
        let needed = (isoBytes + (1 << 30) + (1 << 30) - 1) >> 30
        return "“\(volume)” doesn’t have enough free space to copy the Windows ISO (about \(needed) GB). Free up space, or choose another location."
    }
}

extension VMLibrary {
    /// Create a Windows VM that still has to be installed. The ISO, the drivers and the answer file go into its bundle.
    /// Cancelling `job` before the VM is saved removes its folder and returns an empty refusal.
    static func createWindowsHVFInstall(name: String, isoPath: String, edition: HvfWindowsEdition? = nil, diskGiB: Int,
                                        drivers: HvfWindowsDriverPayloadFetch.Prepared,
                                        inspectedISO: HvfMediaFileVersion? = nil,
                                        e2eUnattendedPath: String? = nil,
                                        storageDir: URL? = nil,
                                        width: Int = 1280, height: Int = 800,
                                        guestResolution: String? = nil,
                                        memMiB: Int = 6144, cpuCount: Int = 4,
                                        networkEnabled: Bool = true,
                                        shareClipboard: Bool = true, shareFolder: Bool = true,
                                        shareToWindowsOnly: Bool = false,
                                        libraryRoot: URL = root,
                                        repoRoot: URL = HvfEngineSession.defaultRepoRoot(),
                                        persist: Bool = true,
                                        job: VMCloneJob = VMCloneJob(),
                                        isoProgress: ((Int) -> Void)? = nil,
                                        publish: (VMConfig, URL) -> VMRegistrationCommitOutcome = { VMLibrary.createOutcome($0, rootURL: $1) }) -> HVFCreationOutcome? {
        let fm = FileManager.default
        // The user's own driver folder: say what is wrong with it before the ISO is copied.
        if let problem = HvfWindowsOwnDrivers.problem(drivers) { return .refused(problem) }
        guard let name = normalizedVMName(name) else { return nil }
        // Each failure the user can act on says what to do, not the general sentence.
        guard isReadableRegularFile(isoPath), let source = HvfMediaFileVersion(resolving: isoPath) else {
            return .refused(CreateFailure.isoUnreadable)
        }
        if let inspectedISO, inspectedISO != source { return .refused(CreateFailure.isoChanged) }
        let storageBase = storageDir ?? libraryRoot
        guard let reserved = reserveDestination(name, storageBase: storageBase, libraryRoot: libraryRoot) else {
            return .refused(CreateFailure.folder(storageBase))
        }
        let slug = reserved.slug
        let destinationRoot = reserved.root
        // A copy can outlast a drive disconnect or a Finder rename. Never roll back a replacement folder.
        guard let reservedID = NativeRuntimeFileIdentity(directoryAt: destinationRoot.path) else {
            return .refused(CreateFailure.folder(storageBase))
        }
        var preserveDestination = false
        defer {
            if !preserveDestination, NativeRuntimeFileIdentity(directoryAt: destinationRoot.path) == reservedID {
                VMCreationDestinationCleanup.removeIfUnpublished(destinationRoot, libraryRoot: libraryRoot)
            }
        }
        let bundle = destinationRoot.appendingPathComponent("bundle.vmbridge", isDirectory: true)
        do {
            for sub in ["disks", "metadata", "logs/hvf"] {
                try fm.createDirectory(at: bundle.appendingPathComponent(sub), withIntermediateDirectories: true)
            }
        } catch {
            return .refused(CreateFailure.folder(storageBase))
        }
        let b = bundle.path
        if let space = CreateFailure.isoSpace(iso: isoPath, destination: bundle) { return .refused(space) }
        let files = HvfWindowsInstallFiles(bundlePath: b)
        let iso = b + "/" + WindowsHVFProductPolicy.installerISO
        isoProgress?(0)
        let installer = URL(fileURLWithPath: isoPath).resolvingSymlinksInPath().path
        guard copyInstaller(from: installer, to: iso, job: job, progress: isoProgress) else {
            return .refused(job.isCancelled ? "" : CreateFailure.isoCopy)
        }
        // An incomplete download can keep growing while copyfile streams it to another drive.
        guard HvfMediaFileVersion(resolving: isoPath) == source, HvfMediaFileVersion(iso)?.size == source.size else {
            return .refused(CreateFailure.isoChanged)
        }
        isoProgress?(100)
        guard cloneOrCopyFile(from: drivers.payloadDirectory, to: files.drivers.path, job: job),
              cloneOrCopyFile(from: drivers.manifestPath, to: files.driverManifest.path, job: job) else {
            return .refused(job.isCancelled ? "" : CreateFailure.folder(storageBase))
        }
        if let e2eUnattendedPath {
            guard cloneOrCopyFile(from: e2eUnattendedPath, to: files.answerFile.path) else { return nil }
        } else {
            WindowsHVFUnattendPolicy.stageHostRegion(at: files.answerFile, repoRoot: repoRoot)
        }
        guard HvfWindowsInstallRequest(isoPath: iso, diskGiB: diskGiB, edition: edition?.index, editionName: edition?.name).save(bundlePath: b) else { return nil }
        var cfg = VMConfig(id: slug, name: name, displayName: name, backendKind: "hvf-engine",
                           bootMode: "windows-hvf", bundlePath: b, runnerPath: "",
                           launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
                           leasesPath: "", guestName: slug,
                           displayWidth: width, displayHeight: height, installPending: true,
                           isoPath: nil, diskPath: "\(b)/disks/hvf-target.raw",
                           memMiB: memMiB, cpuCount: cpuCount, networkEnabled: networkEnabled, experimental3DAllowed: false)
        cfg.guestResolution = guestResolution
        cfg.setSharesClipboard(shareClipboard)
        VMLibrary.windowsShareRegistrationLock.lock()
        defer { VMLibrary.windowsShareRegistrationLock.unlock() }
        if shareFolder {
            cfg.enableNewWindowsShare(otherRegistrations: VMLibrary.scan(rootURL: libraryRoot).configs,
                                      toWindowsOnly: shareToWindowsOnly)
        }
        guard NativeRuntimeFileIdentity(directoryAt: destinationRoot.path) == reservedID else {
            return .refused(CreateFailure.folder(storageBase))
        }
        guard job.beginPublication() else { return .refused("") }
        guard let outcome = HVFCreationOutcome.publish(cfg, libraryRoot: libraryRoot,
            persist: persist, preserving: { preserveDestination = true }, using: publish) else { return nil }
        preserveDestination = true
        return outcome
    }

    /// Finder’s Locked flag follows both APFS clones and COPYFILE_STAT. Keep the fast clone
    /// for ordinary installers. A locked download still needs a removable private copy, even on Cancel.
    private static func copyInstaller(from source: String, to destination: String, job: VMCloneJob,
                                      progress: ((Int) -> Void)?) -> Bool {
        var info = stat()
        guard lstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        var flags = COPYFILE_DATA | COPYFILE_DATA_SPARSE | COPYFILE_XATTR | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC
        if info.st_flags & UInt32(UF_IMMUTABLE) == 0 { flags |= COPYFILE_CLONE }
        return job.copy(from: source, to: destination, flags: copyfile_flags_t(flags), progress: progress)
    }
}
