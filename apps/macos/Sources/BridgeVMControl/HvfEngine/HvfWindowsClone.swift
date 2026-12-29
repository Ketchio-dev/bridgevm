import Foundation

// An external duplicate reserves an empty library entry until vm.json is published.
// Leave Finder a hint if the app exits during the copy. It never authorizes cleanup.
struct VMCloneLocation: Codable {
    let path: String
    let folder: VMRelocationJournal.Folder
    static let attribute = "io.bridgevm.duplicate"

    static func remember(_ destination: URL, at entry: URL) -> Bool {
        guard let folder = VMRelocationJournal.Folder(destination.path),
              let data = try? JSONEncoder().encode(Self(path: destination.path, folder: folder)) else { return false }
        return data.withUnsafeBytes {
            setxattr(entry.path, attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW | XATTR_CREATE) == 0
        }
    }

    static func issue(at entry: URL) -> VMLibraryIssue? {
        var bytes = [UInt8](repeating: 0, count: 8192)
        let n = bytes.withUnsafeMutableBytes {
            getxattr(entry.path, attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        guard n > 0, let hint = try? JSONDecoder().decode(Self.self, from: Data(bytes.prefix(n))),
              hint.path.hasPrefix("/"), !hint.path.utf8.contains(0) else { return nil }
        let destination = URL(fileURLWithPath: hint.path, isDirectory: true)
        guard destination.lastPathComponent == entry.lastPathComponent else { return nil }
        let present = VMRelocationJournal.Folder(hint.path) == hint.folder
        let message = present
            ? "This duplicate hasn’t finished. If copying stopped, check the original VM and keep this folder until you’ve verified its contents."
            : "BridgeVM couldn’t find the unfinished duplicate. Reconnect its drive and refresh the library. Last location: \(hint.path)"
        return VMLibraryIssue(entry, file: entry.appendingPathComponent("vm.json"),
                              unfinishedCopy: present ? destination : nil, message: message)
    }
}

extension VMLibrary {
    /// APFS-clone an installed Windows HVF bundle while deliberately starting
    /// the copy with a distinct TPM identity. The copied encrypted TPM state is
    /// retained inside the new bundle as a source-copy archive and receipted.
    static func cloneWindowsHVF(
        name: String,
        template: VMConfig,
        storageDir: URL? = nil,
        libraryRoot: URL = root,
        keyStore: VTPMStateKeyManaging = KeychainVTPMStateKeyStore(),
        job: VMCloneJob = VMCloneJob(),
        sync: (URL) throws -> Void = DurableFile.sync,
        beforeCopy: () -> Bool = { true },
        afterCopy: () -> Bool = { true }
    ) -> VMConfig? {
        let sourceBundle = URL(fileURLWithPath: template.bundlePath, isDirectory: true)
        let storageBase = storageDir ?? libraryRoot
        guard template.engineKind == .hvfEngine,
              template.installPending != true,
              !VMRelocationJournal.isPending(template, rootURL: libraryRoot),
              let name = normalizedVMName(name),
              isReadableDirectory(template.bundlePath),
              HvfWindowsCloneSource.refusal(for: template, phase: .copy) == nil,
              VMRelocationPaths.isSafe(source: sourceBundle, destination: storageBase),
              let reserved = reserveDestination(
                  name,
                  storageBase: storageBase,
                  libraryRoot: libraryRoot
              ) else { return nil }
        let slug = reserved.slug
        let destinationRoot = reserved.root
        // When the files go elsewhere, reserve the name in the library too. Another creator
        // must not take it while we copy. Only clean up directories we still own.
        let entry = libraryRoot.appendingPathComponent(slug, isDirectory: true)
        guard let storageID = NativeRuntimeFileIdentity(directoryAt: destinationRoot.path) else { return nil }
        if NativeRuntimeFileIdentity(directoryAt: entry.path) != storageID, mkdir(entry.path, S_IRWXU) != 0 {
            if NativeRuntimeFileIdentity(directoryAt: destinationRoot.path) == storageID { rmdir(destinationRoot.path) }
            return nil
        }
        guard let entryID = NativeRuntimeFileIdentity(directoryAt: entry.path) else { return nil }
        func stillReserved() -> Bool {
            NativeRuntimeFileIdentity(directoryAt: entry.path) == entryID
                && NativeRuntimeFileIdentity(directoryAt: destinationRoot.path) == storageID
        }
        let remembered = entryID != storageID && VMCloneLocation.remember(destinationRoot, at: entry)
        var succeeded = false
        defer {
            if remembered, NativeRuntimeFileIdentity(directoryAt: entry.path) == entryID {
                _ = removexattr(entry.path, VMCloneLocation.attribute, XATTR_NOFOLLOW)
            }
            if !succeeded, stillReserved() {
                VMCreationDestinationCleanup.removeIfUnpublished(destinationRoot, libraryRoot: libraryRoot)
            } else if !succeeded, entryID != storageID, NativeRuntimeFileIdentity(directoryAt: entry.path) == entryID {
                rmdir(entry.path) // a disconnected drive or renamed destination; release only the empty library entry
            }
        }
        let bundle = destinationRoot.appendingPathComponent("bundle.vmbridge", isDirectory: true)
        guard beforeCopy(), stillReserved(), cloneOrCopyFile(from: template.bundlePath, to: bundle.path, job: job) else { return nil }
        /// Files first, then the folders that name them. A drive pulled after the duplicate is listed must hold all of it.
        func syncCopy() throws {
            let paths = [""] + (try FileManager.default.subpathsOfDirectory(atPath: bundle.path))
            let items = paths.reversed().map { $0.isEmpty ? bundle : bundle.appendingPathComponent($0) }
            for item in items + [destinationRoot, storageBase] {
                if job.isCancelled { throw CancellationError() }
                let type = try FileManager.default.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType
                if type == .typeRegular || type == .typeDirectory { try sync(item) }
            }
        }
        // Check the actual copy too: the source may have changed since admission.
        guard NativeRuntimeFileIdentity(directoryAt: bundle.appendingPathComponent("metadata").path) != nil,
              HvfWindowsCloneSource.hasLocalHistory(bundle) else { return nil }
        do {
            if !template.isLinux { try HvfLiveSnapshot.dropMemory(bundle: bundle) }
            try syncCopy()
        } catch { return nil }
        guard afterCopy(), stillReserved(), !FileManager.default.fileExists(atPath: entry.appendingPathComponent("vm.json").path),
              job.beginPublication()
        else { return nil }

        let lifecycle = VTPMIdentityLifecycle(keyStore: keyStore)
        let copiedState = bundle.appendingPathComponent("metadata/vtpm", isDirectory: true)
        do {
            _ = try lifecycle.prepareClonedIdentity(
                newStableVMID: slug,
                copiedStateDirectory: copiedState
            )
        } catch { return nil }

        guard archiveCopiedEvidence(in: bundle) else { return nil }
        // Again for the new TPM folder; what is already on the drive takes no time.
        do { try syncCopy() } catch { return nil }

        let cfg = template.windowsCloneRegistration(slug: slug, name: name, bundle: bundle)
        guard createRegistration(cfg, rootURL: libraryRoot, preserving: { succeeded = true }) else { return nil }
        succeeded = true
        return cfg
    }

    /// The copy starts with fresh run evidence; the source's is kept as a source-copy archive. The
    /// copied Windows already has the guest agent, so its `guest-agent-seen` marker stays: without
    /// it the copy's first start attaches the Guest Tools disk again and misreads a slow agent as
    /// missing tools.
    static func archiveCopiedEvidence(in bundle: URL, now: Date = Date()) -> Bool {
        let fm = FileManager.default
        let evidence = bundle.appendingPathComponent("logs/hvf", isDirectory: true)
        var agentSeen = false
        if fm.fileExists(atPath: evidence.path) {
            agentSeen = fm.fileExists(atPath: evidence.appendingPathComponent(agentSeenMarkerName).path)
            let archive = bundle.appendingPathComponent(
                "logs/hvf-source-copy-\(Int(now.timeIntervalSince1970))", isDirectory: true)
            do { try fm.moveItem(at: evidence, to: archive) } catch { return false }
        }
        do { try fm.createDirectory(at: evidence, withIntermediateDirectories: true) } catch { return false }
        if agentSeen { _ = fm.createFile(atPath: evidence.appendingPathComponent(agentSeenMarkerName).path, contents: nil) }
        return true
    }

    static let agentSeenMarkerName = "guest-agent-seen"
}
