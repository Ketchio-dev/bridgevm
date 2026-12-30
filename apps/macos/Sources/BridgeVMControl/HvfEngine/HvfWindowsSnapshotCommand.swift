import Foundation
import Darwin

enum HvfWindowsSnapshotCommand {
    enum Operation { case create, restore, delete }

    static let errorDomain = "BridgeVM.HvfWindowsSnapshot"

    /// What a failure was, as its error code. The English description is for the CLI and the event
    /// feed; the card shows its own sentence for each (HvfWindowsSnapshotModel.message).
    enum Failure: Int {
        /// The helper failed; its output is the description.
        case helper = 1
        case notStopped, settingsUnsaved, notLibraryVM, helperMissing, unsafeFolder, noSnapshot
        /// The chosen snapshot was deleted since the list was shown (by the CLI, or in Finder).
        case snapshotGone
        /// The disk belongs to a suspended Windows.
        case suspended
        /// A snapshot of the running Windows failed; the description is the sentence to show.
        case live
        case missingMedia, registrationChanged, unavailablePair
    }

    static func notStopped() -> NSError {
        failure("the VM is running, or other work holds it", .notStopped)
    }

    struct Plan {
        let executable: URL
        let disk: URL
        let vars: URL
        var snapshot: URL
        let vmID: String
        var name: String? = nil
        var rollback = false
        var hasDataDisks = false
        var bundle: URL { disk.deletingLastPathComponent().deletingLastPathComponent() }

        func arguments(for operation: Operation) throws -> [String] {
            switch operation {
            case .create:
                return ["create", disk.path, vars.path, snapshot.path, vmID]
            case .restore:
                return ["restore", snapshot.path, disk.path, vars.path]
            case .delete:
                return []
            }
        }
    }

    static func plan(
        config: HvfEngineConfig,
        repoRoot: URL,
        operation: Operation,
        target: URL? = nil,
        name: String? = nil,
        fileManager: FileManager = .default
    ) throws -> Plan {
        let disk = URL(fileURLWithPath: config.targetDiskPath).standardizedFileURL
        let bundle = disk.deletingLastPathComponent().deletingLastPathComponent()
        let vars = URL(fileURLWithPath: config.uefiVarsPath).standardizedFileURL
        let expectedDisk = bundle.appendingPathComponent("disks/hvf-target.raw")
        let expectedVars = bundle.appendingPathComponent("metadata/hvf-vars.fd")
        if disk.path == expectedDisk.path, vars.path == expectedVars.path,
           config.vtpmKeyID != nil, !fileManager.fileExists(atPath: bundle.path) {
            throw failure("the VM’s folder is unavailable", .missingMedia)
        }
        guard disk.path == expectedDisk.path, vars.path == expectedVars.path,
              canonical(disk), canonical(vars) else {
            throw failure("snapshot media is outside the managed Windows HVF bundle", .notLibraryVM)
        }
        guard let vmID = config.vtpmKeyID, vmID == VMConfig.slugify(vmID) else {
            throw failure("snapshot requires the VM stable identifier", .notLibraryVM)
        }
        guard regularFile(disk), regularFile(vars) else {
            throw failure("the managed disk or boot settings are unavailable", .unavailablePair)
        }
        let executable = try helper(in: repoRoot, fileManager: fileManager)
        if operation != .delete, HvfSuspend.isSuspended(bundlePath: bundle.path) {
            throw failure("The VM is suspended", .suspended)
        }
        let directory = HvfWindowsSnapshotStore.directory(bundle: bundle)
        let snapshot: URL
        if operation == .create {
            let occupied = Set((try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [])
            snapshot = HvfWindowsSnapshotStore.nextURL(bundle: bundle, occupied: occupied)
        } else {
            guard let selected = target ?? HvfWindowsSnapshotStore.list(bundle: bundle).first?.url else {
                throw failure("the verified powered-off snapshot is unavailable", .noSnapshot)
            }
            snapshot = try HvfWindowsSnapshotStore.validatedTarget(selected, bundle: bundle)
        }
        let parent = snapshot.deletingLastPathComponent()
        guard canonical(bundle), canonical(snapshot.deletingLastPathComponent().deletingLastPathComponent()) else {
            throw failure("snapshot destination crosses a symbolic link", .unsafeFolder)
        }
        if operation == .restore {
            guard regularDirectory(snapshot), canonical(snapshot) else {
                throw failure("the verified powered-off snapshot is unavailable", .noSnapshot)
            }
        } else if fileManager.fileExists(atPath: parent.path) {
            guard regularDirectory(parent), canonical(parent) else {
                throw failure("snapshot directory is unsafe", .unsafeFolder)
            }
        }
        return Plan(
            executable: executable, disk: disk, vars: vars, snapshot: snapshot, vmID: vmID, name: name,
            rollback: config.rollback, hasDataDisks: !config.dataDisks.isEmpty)
    }

    /// A successful operation may carry a non-fatal display-name notice.
    static func run(_ operation: Operation, plan: Plan, savingCurrent: Bool = false,
                    progress: (@Sendable (Int) -> Void)? = nil,
                    checkAdmission: @escaping @Sendable () async throws -> Void = {}) async throws -> String? {
        try await Task.detached {
            try await checkAdmission()
            if operation == .delete {
                try HvfWindowsSnapshotStore.delete(plan.snapshot, bundle: plan.bundle)
                return nil
            }
            let arguments = try plan.arguments(for: operation)
            try await checkAdmission()
            if operation == .create {
                let created = try HvfHelperProcess.$diskCheck.withValue(progress) {
                    try create(plan: plan, arguments: arguments)
                }
                try await checkAdmission()
                return nameCreated(created)
            }
            return try HvfHelperProcess.$diskCheck.withValue(progress) {
                if savingCurrent { return try restoreSavingCurrent(plan: plan) }
                return try restore(plan: plan, arguments: arguments)
            }
        }.value
    }

    /// The two steps must share a single powered-off media lease. Never substitute two helper calls.
    private static func restoreSavingCurrent(plan: Plan) throws -> String? {
        var backup = plan
        let store = plan.snapshot.deletingLastPathComponent()
        var occupied = Set(try FileManager.default.contentsOfDirectory(atPath: store.path))
        occupied.insert(plan.snapshot.lastPathComponent)
        backup.snapshot = HvfWindowsSnapshotStore.nextURL(bundle: plan.bundle, occupied: occupied)
        backup.name = "Before restore"
        backup = try claim(backup)
        let id = backup.snapshot.lastPathComponent
        guard let reserved = NativeRuntimeFileIdentity(directoryAt: backup.snapshot.path) else { throw CocoaError(.fileWriteUnknown) }
        defer {
            if NativeRuntimeFileIdentity(directoryAt: backup.snapshot.path) == reserved { _ = rmdir(backup.snapshot.path) }
        }
        let notice = try restore(plan: plan, arguments: ["restore-saving", plan.snapshot.path, plan.disk.path,
                                                         plan.vars.path, backup.snapshot.path, plan.vmID])
        let label = nameCreated(backup) == nil ? "“Before restore” (\(id))" : id
        return (notice ?? "Snapshot restored.") + " The previous disk and boot settings are in \(label)."
    }

    /// Shared by the session and native CLI. The restored Windows may run older Guest Tools than the
    /// app's, and this app session already tried (or skipped) their update, which the probe tries once
    /// per session: forgetting that attempt updates them at the next start. It may have none at all (taken
    /// before they were installed): forgetting that the replaced one had them attaches their drive at the
    /// next start and says they are missing if no agent comes; one that has them notes it again at its start.
    /// Returns what to tell the user about a restore that worked.
    static func restore(plan: Plan, arguments: [String], libraryRoot: URL? = nil) throws -> String? {
        let expected = HvfLiveSnapshot.Expected(plan.snapshot)
        // A readable disk can belong to a damaged live session. Check it before
        // the helper is allowed to replace the user's current disk and firmware.
        _ = try checkSession(plan.snapshot, helper: plan.executable, before: expected.memory)
        _ = try invoke(plan.executable, arguments)
        try? FileManager.default.removeItem(at: plan.bundle.appendingPathComponent("metadata/agent-update.json"))
        try? FileManager.default.removeItem(at: plan.bundle.appendingPathComponent("logs/hvf/" + VMLibrary.agentSeenMarkerName))
        // Unlike the app's reservation, the standalone CLI doesn't hold the Settings sheet.
        // Use the saved choices after the disk copy, not the ones at the start of a long restore.
        if let libraryRoot, FileManager.default.fileExists(atPath: HvfLiveSnapshot.stateFile(plan.snapshot).path) {
            guard let latest = try? NativeLibraryReader.readConfig(rootURL: libraryRoot, id: plan.vmID),
                  URL(fileURLWithPath: latest.bundlePath).standardizedFileURL.path == plan.bundle.path else {
                return HvfLiveSnapshot.memoryLost
            }
            return HvfLiveSnapshot.restoreMemory(snapshot: plan.snapshot, bundle: plan.bundle,
                rollback: latest.rollbackEnabled == true, hasDataDisks: !HvfDataDisks.names(latest.dataDisks).isEmpty,
                expected: expected)
        }
        return HvfLiveSnapshot.restoreMemory(snapshot: plan.snapshot, bundle: plan.bundle,
                                             rollback: plan.rollback, hasDataDisks: plan.hasDataDisks, expected: expected)
    }

    /// Shared by the session and native CLI: mkdir claims an empty destination exclusively.
    /// The helper accepts it and publishes with rename; a competing creator must choose a sibling.
    /// `bundle` is the VM's folder when the plan's media are copies elsewhere (HvfLiveSnapshot).
    private static func claim(_ plan: Plan, bundle: URL? = nil) throws -> Plan {
        let parent = plan.snapshot.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        guard canonical(parent), regularDirectory(parent) else {
            throw failure("snapshot directory is unsafe", .unsafeFolder)
        }
        func occupiedSidecar(_ url: URL) throws -> Bool {
            var info = stat()
            if lstat(url.path, &info) == 0 { return true }
            guard errno == ENOENT else { throw DurableFile.posixError() }
            return false
        }
        var claimed = plan
        while true {
            let target = claimed.snapshot
            if mkdir(target.path, 0o700) == 0 {
                // A live save can take seconds between planning and claiming. Never
                // pair a new disk with memory or TPM state left behind in that gap.
                let sidecars = [HvfLiveSnapshot.stateFile(target), HvfLiveSnapshot.tpmFile(target)]
                do {
                    // A leftover label would silently give an unnamed save the wrong title.
                    // A directory at the label path cannot be read as a name; naming
                    // still reports a warning without blocking the snapshot itself.
                    if try !sidecars.contains(where: occupiedSidecar),
                       !regularFile(HvfWindowsSnapshotStore.nameFile(target)) { return claimed }
                } catch {
                    rmdir(target.path)
                    throw error
                }
                guard rmdir(target.path) == 0 else { throw DurableFile.posixError() }
            } else if errno != EEXIST {
                throw DurableFile.posixError()
            }
            var occupied = Set(try FileManager.default.contentsOfDirectory(atPath: parent.path))
            occupied.insert(target.lastPathComponent)
            claimed.snapshot = HvfWindowsSnapshotStore.nextURL(bundle: bundle ?? plan.bundle,
                now: HvfWindowsSnapshotStore.timestamp(target.lastPathComponent) ?? Date(), occupied: occupied)
        }
    }

    /// `prepare` runs once the snapshot's folder is reserved, before the helper.
    static func create(plan: Plan, bundle: URL? = nil, arguments: [String],
                       prepare: (Plan) throws -> Void = { _ in }) throws -> Plan {
        let claimed = try claim(plan, bundle: bundle)
        // Remove only an empty failed reservation, never a published snapshot or unexpected data.
        defer { _ = rmdir(claimed.snapshot.path) }
        var arguments = arguments
        arguments[3] = claimed.snapshot.path
        try prepare(claimed)
        _ = try invoke(claimed.executable, arguments)
        return claimed
    }

    /// Create already hashed both members into the manifest; restore verifies them before use.
    static func nameCreated(_ plan: Plan) -> String? {
        if let name = plan.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            do {
                try name.write(to: HvfWindowsSnapshotStore.nameFile(plan.snapshot), atomically: true, encoding: .utf8)
            } catch {
                return "The snapshot was created and will appear under its date because its name couldn’t be saved."
            }
        }
        return nil
    }

    static func helper(in repoRoot: URL, fileManager: FileManager = .default) throws -> URL {
        let executable = repoRoot.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        guard canonical(executable), regularFile(executable),
              fileManager.isExecutableFile(atPath: executable.path) else {
            throw failure("the bundled snapshot helper is missing or unsafe", .helperMissing)
        }
        return executable
    }

    enum MemoryCheck {
        case absent, unavailable, older, checked

        var detail: String {
            switch self {
            case .absent: return "There was no saved session to check."
            case .unavailable: return "Saved memory was unavailable and couldn’t be checked."
            case .older: return "This older session has no memory checksums."
            case .checked: return "The saved memory and device checksums match."
            }
        }
    }

    private static var badSession: NSError {
        failure("Couldn’t verify the saved session. Check the drive or choose another snapshot before restoring.", .live)
    }

    private static func checkSession(_ snapshot: URL, helper: URL,
                                     before: HvfLiveSnapshot.Expected.Sidecar) throws -> MemoryCheck {
        let memory = HvfLiveSnapshot.stateFile(snapshot)
        switch before {
        case .absent: return .absent
        case .unavailable: return .unavailable
        case .file:
            do {
                let reply = try invoke(helper, ["verify-memory", memory.path])
                guard HvfLiveSnapshot.Expected.Sidecar(memory) == before else { throw badSession }
                let checked = reply.split(whereSeparator: \.isNewline).contains {
                    $0.split(whereSeparator: \.isWhitespace) == ["memory_checked", "true"]
                }
                return checked ? .checked : .older
            } catch let cancel as HvfHelperProcess.Cancelled {
                throw cancel
            } catch {
                throw badSession
            }
        }
    }

    /// A live snapshot keeps memory beside the saved disk, outside its manifest.
    static func verify(_ snapshot: URL, helper: URL) throws -> MemoryCheck {
        let memory = HvfLiveSnapshot.stateFile(snapshot)
        let before = HvfLiveSnapshot.Expected.Sidecar(memory)
        let result = try checkSession(snapshot, helper: helper, before: before)
        _ = try invoke(helper, ["verify", snapshot.path])
        guard HvfLiveSnapshot.Expected.Sidecar(memory) == before else { throw badSession }
        return result
    }

    static func invoke(_ executable: URL, _ arguments: [String]) throws -> String {
        var report: ((Int) -> Void)?
        if arguments.first == "restore-saving", let progress = HvfHelperProcess.diskCheck {
            // One invocation checks the current disk, then the selected snapshot.
            // Give each check half the range, including when the disk grew between them.
            var saved = false
            report = { percent in
                progress((saved ? 50 : 0) + percent / 2)
                if percent == 100 { saved = true }
            }
        }
        let completion = try HvfHelperProcess.run(executable, arguments, progress: report)
        guard completion.succeeded else { throw failure(completion.diagnostic) }
        return completion.text
    }

}

extension HvfWindowsSnapshotCommand {
    static func regularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    static func regularDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    static func canonical(_ url: URL) -> Bool {
        url.standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func failure(_ message: String, _ code: Failure = .helper) -> NSError {
        NSError(domain: errorDomain, code: code.rawValue,
                userInfo: [NSLocalizedDescriptionKey: message.isEmpty ? "snapshot operation failed" : message])
    }
}
