import Foundation

struct VMLibraryIssue: Identifiable, Equatable, Sendable {
    let path: String
    let entry: URL
    let message: String
    private let unfinishedCopy: URL?
    var id: String { path }
    var revealURL: URL { unfinishedCopy ?? entry }
    var displayPath: String { unfinishedCopy?.path ?? path }

    init(_ entry: URL, file: URL? = nil, unfinishedCopy: URL? = nil, message: String) {
        self.entry = entry
        self.unfinishedCopy = unfinishedCopy
        self.path = (file ?? entry).path
        self.message = message
    }
}

struct VMLibraryScan: Sendable {
    let configs: [VMConfig]
    let issues: [VMLibraryIssue]
}

enum VMLibraryDeletionImpact: Equatable {
    case managedBundleDeleted
    case registrationOnly
}

/// Manages MANY VMs on disk: each VM is a `vm.json` under the library dir.
/// This is the multi-VM substrate — the app enumerates, creates, and deletes
/// VMs here, and each VMConfig points at its own bundle (disks + metadata).
enum VMLibrary {
    static let maximumConfigBytes = 1_048_576

    /// ~/Library/Application Support/BridgeVM/vms/<slug>/vm.json
    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("BridgeVM/vms", isDirectory: true)
    }

    /// Enumerate all VMs in the library (sorted by display name).
    /// `moving`: VMs this app is moving right now, whose unfinished-move record is not a problem.
    static func scan(rootURL: URL = root, moving: Set<String> = [], recoverMoves: Bool = false) -> VMLibraryScan {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        } catch {
            return VMLibraryScan(configs: [], issues: [
                VMLibraryIssue(rootURL, message: "BridgeVM could not open the library folder. Check its location and permissions in Finder.")
            ])
        }
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            )
        } catch {
            return VMLibraryScan(configs: [], issues: [
                VMLibraryIssue(rootURL, message: "BridgeVM could not list the library folder. Check that the folder is readable in Finder.")
            ])
        }
        var decoded: [(directory: URL, config: VMConfig)] = []
        var issues: [VMLibraryIssue] = []
        for dir in entries {
            let values: URLResourceValues
            do {
                values = try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            } catch {
                issues.append(VMLibraryIssue(dir, message: "BridgeVM could not identify this library entry. Check that it is a readable folder."))
                continue
            }
            if values.isSymbolicLink == true {
                issues.append(VMLibraryIssue(dir, message: "BridgeVM skipped this link. Move the VM’s actual folder into the library instead."))
                continue
            }
            guard values.isDirectory == true, !VMLibraryInternalEntries.isSourceCache(dir) else { continue }
            let canonicalID = VMConfig.slugify(dir.lastPathComponent)
            guard dir.lastPathComponent == canonicalID else {
                issues.append(VMLibraryIssue(
                    dir,
                    message: "BridgeVM skipped this folder because its name does not match the expected VM ID “\(canonicalID)”."
                ))
                continue
            }
            let f = dir.appendingPathComponent("vm.json")
            do {
                let fileValues = try f.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard fileValues.isSymbolicLink != true, fileValues.isRegularFile == true else {
                    issues.append(VMLibraryIssue(
                        dir, file: f,
                        message: "BridgeVM skipped this VM because its vm.json isn’t an ordinary file. Replace it with the original vm.json."
                    ))
                    continue
                }
                guard let fileSize = fileValues.fileSize, fileSize <= maximumConfigBytes else {
                    issues.append(VMLibraryIssue(
                        dir, file: f,
                        message: "This VM’s vm.json is too large to read. Restore it from a backup."
                    ))
                    continue
                }
                let data = try Data(contentsOf: f)
                var cfg = try JSONDecoder().decode(VMConfig.self, from: data)
                // The directory is authoritative; never trust a persisted path-like ID.
                cfg.id = canonicalID
                let recovery = HvfWindowsInstallFinalization.reconcile(config: cfg, libraryRoot: rootURL)
                cfg = recovery.config
                if let message = recovery.issue { issues.append(VMLibraryIssue(dir, file: f, message: message)) }
                decoded.append((dir, cfg))
            } catch is DecodingError {
                issues.append(VMLibraryIssue(dir, file: f, message: "BridgeVM could not read the settings in vm.json. Check the file or restore it from a backup."))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                if let issue = VMCloneLocation.issue(at: dir) {
                    issues.append(issue)
                    continue
                }
                // A creation, duplicate or import that is still running also has no vm.json yet.
                issues.append(VMLibraryIssue(dir, file: f, message: "This folder has no vm.json. If no setup, import or duplicate is in progress, check the folder in Finder and keep any VM disks."))
            } catch {
                issues.append(VMLibraryIssue(dir, file: f, message: "BridgeVM could not open vm.json. Check that the file exists and is readable."))
            }
        }
        var out: [VMConfig] = []
        for (slug, candidates) in Dictionary(grouping: decoded, by: { $0.config.slug }) {
            if !moving.contains(slug), candidates.contains(where: { VMRelocationJournal.isPending($0.config, rootURL: rootURL) }) {
                if recoverMoves, candidates.count == 1, let candidate = candidates.first,
                   let recovery = VMRelocationJournal.recover(candidate.config, rootURL: rootURL) {
                    issues.append(VMLibraryIssue(candidate.directory, unfinishedCopy: recovery.leftover, message: recovery.message))
                    out.append(recovery.config)
                    continue
                }
                for candidate in candidates {
                    issues.append(VMLibraryIssue(candidate.directory,
                        message: VMRelocationJournal.recoveryIssue(candidate.config, rootURL: rootURL)))
                }
                continue
            }
            guard candidates.count == 1 else {
                for candidate in candidates {
                    issues.append(VMLibraryIssue(
                        candidate.directory,
                        message: "More than one library entry uses the VM ID “\(slug)”. BridgeVM skipped each conflicting entry."
                    ))
                }
                continue
            }
            out.append(candidates[0].config)
        }
        let sorted = out.sorted {
            let order = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
            return order == .orderedSame ? $0.slug < $1.slug : order == .orderedAscending
        }
        return VMLibraryScan(configs: sorted, issues: issues.sorted { $0.path < $1.path })
    }

    static func list(rootURL: URL = root) -> [VMConfig] {
        scan(rootURL: rootURL).configs
    }

    @discardableResult
    static func delete(_ slug: String, rootURL: URL = root) -> Bool {
        let dir = rootURL.appendingPathComponent(VMConfig.slugify(slug), isDirectory: true)
        do {
            try FileManager.default.removeItem(at: dir)
            return true
        } catch {
            return false
        }
    }

    /// Derived from `deletionTarget`, so the dialog's named bundle and this agree.
    static func deletionImpact(for config: VMConfig, rootURL: URL = root) -> VMLibraryDeletionImpact {
        deletionTarget(for: config, rootURL: rootURL) == nil ? .registrationOnly : .managedBundleDeleted
    }

    /// One-time import of the legacy single ~/.bridgevm-control/config.json into
    /// the library, so the VM the user already runs shows up as the first entry.
    @discardableResult
    static func migrateLegacyIfNeeded(rootURL: URL, legacy: VMConfig?) -> Bool {
        let current = scan(rootURL: rootURL)
        guard current.configs.isEmpty, current.issues.isEmpty, var legacy else { return false }
        if legacy.id == nil { legacy.id = VMConfig.slugify(legacy.name) }
        if legacy.bootMode == nil { legacy.bootMode = "direct-kernel" }
        return createRegistration(legacy, rootURL: rootURL)
    }
}

extension VMLibrary {
    /// A handle may rewrite only the unchanged, still-present registration it was
    /// built from; a moved, replaced or removed VM is never reverted or resurrected.
    static func isCurrentRegistration(_ config: VMConfig, rootURL: URL) -> Bool {
        var registered = config
        registered.id = config.slug
        return (try? NativeLibraryReader.readConfig(rootURL: rootURL, id: config.slug)) == registered
    }
}

extension VMLibrary {
    static func recoverWindowsHVFMove(original: VMConfig, moved: VMConfig, pending: URL,
                                     rootURL: URL, fileManager: FileManager, acrossVolumes: Bool, copyID: UUID) {
        let source = URL(fileURLWithPath: original.bundlePath, isDirectory: true)
        let destination = URL(fileURLWithPath: moved.bundlePath, isDirectory: true)
        do {
            try relocateItem(at: destination, to: source, fileManager: fileManager,
                             acrossVolumes: acrossVolumes, copyID: copyID,
                             registration: pending.deletingLastPathComponent()) {
                try VMRelocationJournal.markWhole(.original, at: source, in: pending)
            }
        } catch MoveFailure.uncertain {
            // The only visible folder may be the one rollback was partway through removing.
            return
        } catch {
            // A refused rollback can still leave the complete VM at the destination.
        }
        if let observed = VMRelocationRecovery.configuration(original: original, moved: moved,
                                                             fileManager: fileManager) {
            if save(observed, rootURL: rootURL) {
                try? fileManager.removeItem(at: pending)
            }
        }
    }

    /// Within a volume a move is a rename. Across volumes FileManager copies every byte, so a sparse
    /// 2 GiB file holding 4 MiB of data arrived as 2 GiB (measured) and moving a VM to another drive
    /// wrote its disk's whole size there. This copies with the holes kept, then removes the source,
    /// once the copy is on the drive itself: a drive
    /// pulled or a power loss just after the move left neither the source nor a whole copy.
    /// The copy has its own name until it is whole: while that name exists, the source was not touched.
    /// `beforeRemoval` runs once the copy is whole at `destination`; if it throws, the source stays.
    static func relocateItem(at source: URL, to destination: URL, fileManager fm: FileManager,
                             acrossVolumes: Bool? = nil, copyID: UUID = UUID(), registration: URL? = nil,
                             beforeRemoval: () throws -> Void = {}) throws {
        let across = acrossVolumes ?? isOnAnotherVolume(source, than: destination.deletingLastPathComponent())
        guard across else { return try moveWithoutReplacing(source, to: destination, fileManager: fm, registration: registration) }
        guard let original = NativeRuntimeFileIdentity(directoryAt: source.path) else { throw MoveFailure.uncertain }
        let copy = VMRelocationJournal.unfinishedCopy(of: destination.path, id: copyID)
        guard cloneOrCopyFile(from: source.path, to: copy.path) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: copy.path])
        }
        guard let staged = NativeRuntimeFileIdentity(directoryAt: copy.path) else { throw MoveFailure.uncertain }
        do {
            try syncTree(copy, fileManager: fm)
            guard staged == NativeRuntimeFileIdentity(directoryAt: copy.path) else { throw MoveFailure.uncertain }
            try moveWithoutReplacing(copy, to: destination, fileManager: fm, registration: registration)
        } catch {
            // A missing or replaced stage could mean the rename took effect.
            guard staged == NativeRuntimeFileIdentity(directoryAt: copy.path) else { throw MoveFailure.uncertain }
            try? fm.removeItem(at: copy)
            throw error
        }
        do {
            // Check both folders again after the drive and the move record have been synced.
            // Either path could now belong to a different folder, even on a different drive.
            guard let published = NativeRuntimeFileIdentity(directoryAt: destination.path) else { throw MoveFailure.uncertain }
            try DurableFile.sync(destination.deletingLastPathComponent())
            guard published == NativeRuntimeFileIdentity(directoryAt: destination.path) else { throw MoveFailure.uncertain }
            try beforeRemoval()
            guard original == NativeRuntimeFileIdentity(directoryAt: source.path),
                  published == NativeRuntimeFileIdentity(directoryAt: destination.path) else { throw MoveFailure.uncertain }
            try fm.removeItem(at: source)
        } catch {
            // The new drive may already have disappeared. Absence now says nothing about publication.
            throw MoveFailure.uncertain
        }
    }

    private enum MoveFailure: Error { case occupied, uncertain }

    /// FileManager refuses an occupied destination, including an empty folder. Serialize just that
    /// rename across BridgeVM moves on drives such as exFAT without RENAME_EXCL. Unrelated programs
    /// need not respect this advisory lock.
    private static func moveWithoutReplacing(_ source: URL, to destination: URL, fileManager fm: FileManager,
                                             registration: URL?) throws {
        let parent = destination.deletingLastPathComponent()
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw DurableFile.posixError() }
        defer { close(fd) }
        // Moving back into the VM’s own library entry (also during rollback) already holds this lock.
        let alreadyLocked = registration?.resolvingSymlinksInPath().path == parent.resolvingSymlinksInPath().path
        guard alreadyLocked || flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw MoveFailure.occupied }
        do {
            try fm.moveItem(at: source, to: destination)
        } catch CocoaError.fileWriteFileExists {
            // A failure after the rename is not a collision.
            guard fm.fileExists(atPath: source.path) else { throw MoveFailure.uncertain }
            throw MoveFailure.occupied
        }
    }

    /// Files first, then the folders that name them, then the folder that names the whole tree.
    private static func syncTree(_ root: URL, fileManager fm: FileManager) throws {
        let paths = [""] + (try fm.subpathsOfDirectory(atPath: root.path))
        for path in paths.reversed() {
            let item = path.isEmpty ? root : root.appendingPathComponent(path)
            let type = try fm.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType
            if type == .typeRegular || type == .typeDirectory { try DurableFile.sync(item) }
        }
        try DurableFile.sync(root.deletingLastPathComponent())
    }

    /// Unknown counts as the same volume: FileManager's move then decides, as before.
    private static func isOnAnotherVolume(_ item: URL, than directory: URL) -> Bool {
        let key = URLResourceKey.volumeIdentifierKey
        guard let a = (try? item.resourceValues(forKeys: [key]))?.allValues[key] as? NSObject,
              let b = (try? directory.resourceValues(forKeys: [key]))?.allValues[key] as? NSObject else { return false }
        return !a.isEqual(b)
    }
}

extension VMLibrary {
    /// New VM publication must not replace a registration created while its
    /// media was being prepared, even when the storage roots are different.
    static func createOutcome(
        _ config: VMConfig, rootURL: URL = root,
        publish: (Data, URL) -> VMRegistrationCommitOutcome = {
            VMRegistrationWriter.commit($0, to: $1, replaceExisting: false)
        }
    ) -> VMRegistrationCommitOutcome {
        saveOutcome(config, rootURL: rootURL, publish: publish)
    }

    static func createRegistration(_ config: VMConfig, rootURL: URL = root,
        preserving preserve: () -> Void = {}) -> Bool {
        let outcome = createOutcome(config, rootURL: rootURL)
        if outcome.preservesPreparedDestination { preserve() }
        return outcome.isCommitted
    }
}

extension VMLibrary {
    /// Deletion recursively removes `<root>/<slug>/`. A stale saved path must not
    /// hide an installer-created `bundle.vmbridge` or first-run imported `bundle`.
    /// External targets of symlinks inside the entry survive recursive deletion.
    static func deletionTarget(for config: VMConfig, rootURL: URL = root) -> URL? {
        let rawEntry = rootURL.appendingPathComponent(config.slug, isDirectory: true)
        if (try? rawEntry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { return nil }
        let entry = rawEntry.resolvingSymlinksInPath().standardizedFileURL
        let saved = URL(fileURLWithPath: config.bundlePath)
        let bundle = saved.resolvingSymlinksInPath().standardizedFileURL
        let entryPrefix = entry.path.hasSuffix("/") ? entry.path : entry.path + "/"
        if bundle.path == entry.path || bundle.path.hasPrefix(entryPrefix) { return saved }
        return ["bundle.vmbridge", "bundle"].lazy
            .map { rawEntry.appendingPathComponent($0, isDirectory: true) }
            .first {
                let values = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                return values?.isDirectory == true && values?.isSymbolicLink != true
            }
    }
}

extension VMLibrary {
    @discardableResult
    static func save(_ config: VMConfig, rootURL: URL = root) -> Bool {
        saveOutcome(config, rootURL: rootURL).isCommitted
    }

    static func saveOutcome(
        _ config: VMConfig, rootURL: URL = root,
        publish: (Data, URL) -> VMRegistrationCommitOutcome = { VMRegistrationWriter.commit($0, to: $1) }
    ) -> VMRegistrationCommitOutcome {
        var cfg = config
        cfg.id = cfg.slug
        let dir = rootURL.appendingPathComponent(cfg.slug, isDirectory: true)
        let configURL = dir.appendingPathComponent("vm.json")
        do {
            if (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
                || (try? configURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                return .notPublished(CocoaError(.fileWriteInvalidFileName))
            }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try cfg.vmJSON(keepingUnknownKeysOf: configURL)
            guard data.count <= maximumConfigBytes else {
                return .notPublished(CocoaError(.fileWriteUnknown,
                    userInfo: [NSLocalizedDescriptionKey: "BridgeVM couldn’t save this VM’s settings because they are too large."]))
            }
            return publish(data, configURL)
        } catch {
            return .notPublished(error)
        }
    }
}

// Failed rollback must not claim the absent original bundle is restored.
extension VMLibrary {
    static func moveWindowsHVFBundle(
        _ config: VMConfig,
        to destinationParent: URL,
        rootURL: URL = root,
        fileManager: FileManager = .default,
        acrossVolumes: Bool? = nil
    ) -> VMConfig? {
        guard VMRelocationReferences.permits(config, rootURL: rootURL) else { return nil }
        let fm = fileManager
        let source = URL(fileURLWithPath: config.bundlePath, isDirectory: true).standardizedFileURL
        let destination = destinationParent.standardizedFileURL
            .appendingPathComponent(source.lastPathComponent, isDirectory: true)
        guard VMRelocationPaths.isSafe(source: source, destination: destination),
              (try? source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory) == true,
              (try? source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
              !fm.fileExists(atPath: destination.path) else { return nil }

        func rebased(_ path: String) -> String {
            guard !path.isEmpty else { return path }
            if path == source.path { return destination.path }
            let prefix = source.path + "/"
            guard path.hasPrefix(prefix) else { return path }
            return destination.path + "/" + path.dropFirst(prefix.count)
        }

        var moved = config
        moved.bundlePath = destination.path
        moved.runnerPath = rebased(config.runnerPath)
        moved.launchSpecPath = rebased(config.launchSpecPath)
        moved.handoffPath = rebased(config.handoffPath)
        moved.sshKeyPath = rebased(config.sshKeyPath)
        moved.leasesPath = rebased(config.leasesPath)
        moved.isoPath = config.isoPath.map(rebased)
        moved.diskPath = config.diskPath.map { VMRelocationDiskPath.rebased($0, source: source, destination: destination) ?? rebased($0) }

        let stateDirectory = destination.appendingPathComponent("metadata/vtpm", isDirectory: true)
        do {
            try fm.createDirectory(at: destinationParent, withIntermediateDirectories: true)
        } catch { return nil }
        guard let fd = VMRelocationJournal.lock(config, rootURL: rootURL) else { return nil }
        defer { close(fd) }
        let copyID = UUID()
        // Decided once: the record says whether this move, and its undo, copies or renames.
        let across = acrossVolumes ?? isOnAnotherVolume(source, than: destinationParent)
        guard let pending = try? VMRelocationJournal.begin(original: config, moved: moved, rootURL: rootURL,
                                                           copyID: copyID, copying: across) else {
            return nil
        }
        do {
            try relocateItem(at: source, to: destination, fileManager: fm, acrossVolumes: across,
                             copyID: copyID, registration: pending.deletingLastPathComponent()) {
                try VMRelocationJournal.markWhole(.destination, at: destination, in: pending)
            }
        } catch MoveFailure.uncertain {
            return nil
        } catch MoveFailure.occupied {
            // Another move won. The winner is not our copy and the original is untouched.
            if isCurrentRegistration(config, rootURL: rootURL), fm.fileExists(atPath: config.bundlePath) {
                try? fm.removeItem(at: pending)
            }
            return nil
        } catch {
            // Nothing reached the destination (a folder BridgeVM can't write to, or the drive with the VM
            // dropped out during the copy, which removes its partial copy): the bundle is where vm.json
            // says, so the record of an unfinished move goes too. Kept, it hid the VM from the library
            // for good, also once that drive was back. A move that left anything at the destination keeps it.
            if VMRelocationRecovery.isAbsent(moved.bundlePath, fileManager: fm) {
                try? fm.removeItem(at: pending)
            }
            return nil
        }
        do {
            guard save(moved, rootURL: rootURL) else { throw CocoaError(.fileWriteUnknown) }
            _ = try VTPMIdentityLifecycle(keyStore: KeychainVTPMStateKeyStore())
                .recordSameIdentityMove(
                    stableVMID: moved.slug,
                    stateDirectory: stateDirectory,
                    sourceBundle: source,
                    destinationBundle: destination
                )
            try fm.removeItem(at: pending)
            return moved
        } catch {
            recoverWindowsHVFMove(original: config, moved: moved, pending: pending,
                                  rootURL: rootURL, fileManager: fm, acrossVolumes: across, copyID: copyID)
            return nil
        }
    }
}

enum VMRelocationDiskPath {
    /// Capture the selected target before moving. An external alias can point
    /// into the bundle even when its saved spelling has no bundle prefix.
    static func rebased(_ path: String, source: URL, destination: URL) -> String? {
        guard !path.isEmpty else { return nil }
        let sourceParts = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let selectedParts = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard selectedParts.starts(with: sourceParts) else { return nil }
        return selectedParts.dropFirst(sourceParts.count).reduce(destination) {
            $0.appendingPathComponent($1)
        }.path
    }
}

enum VMRelocationRecovery {
    private enum Location { case directory, absent, uncertain }

    /// Observe location only. A present directory does not prove complete media.
    static func configuration(original: VMConfig, moved: VMConfig,
                              fileManager: FileManager = .default) -> VMConfig? {
        switch (location(original.bundlePath, fileManager), location(moved.bundlePath, fileManager)) {
        case (.directory, .absent): return original
        case (.absent, .directory): return moved
        default: return nil
        }
    }

    /// Nothing at the path: not a directory, not something BridgeVM couldn't read.
    static func isAbsent(_ path: String, fileManager: FileManager = .default) -> Bool {
        location(path, fileManager) == .absent
    }

    private static func location(_ path: String, _ fileManager: FileManager) -> Location {
        do {
            let attributes = try fileManager.attributesOfItem(atPath: path)
            return attributes[.type] as? FileAttributeType == .typeDirectory ? .directory : .uncertain
        } catch {
            let error = error as NSError
            if error.domain == NSCocoaErrorDomain,
               error.code == CocoaError.fileNoSuchFile.rawValue || error.code == CocoaError.fileReadNoSuchFile.rawValue {
                return .absent
            }
            return .uncertain
        }
    }
}
