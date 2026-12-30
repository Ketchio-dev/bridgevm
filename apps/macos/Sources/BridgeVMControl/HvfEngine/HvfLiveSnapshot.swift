import Foundation
import BridgeVMRuntimeIO

/// A snapshot taken while Windows runs. input.ctl `SAVE <folder>` stops the VM for the seconds it takes to write
/// its memory and devices to the folder (`suspend.state`), the TPM's part of that (`tpm`) and clones of the disk and
/// UEFI variables (the probe's suspend.rs); Windows then runs on while the snapshot helper makes a normal snapshot of the clones.
/// The memory, and the TPM's part of it, sit beside the snapshot as its name does. Restoring puts them where a
/// suspend does, so the next start continues Windows from that moment.
enum HvfLiveSnapshot {
    static let diskCopyNotice = "This VM was running. A disk copy can miss recent writes. For a clean copy, shut down the VM and take a new snapshot."
    static let memoryLost = "The disk was restored, but not what Windows had open. The next start is like one after a power loss."

    static func stagingURL(bundle: URL) -> URL { bundle.appendingPathComponent("metadata/live-snapshot", isDirectory: true) }
    static func stateFile(_ snapshot: URL) -> URL { snapshot.appendingPathExtension("state") }
    static func tpmFile(_ snapshot: URL) -> URL { snapshot.appendingPathExtension("tpm") }

    /// Presence only. The VMM checks the saved state itself when resuming.
    static func hasMemory(_ file: URL) -> Bool {
        if case .file = Expected.Sidecar(file) { return true }
        return false
    }
    /// Where the VMM looks for the TPM state of the Windows it continues (tpm_libtpms.rs).
    static func savedTPM(bundle: URL) -> URL { bundle.appendingPathComponent("metadata/vtpm/tpm2-00.volatilestate") }

    /// Why the VM can't be saved while it runs, from `BVSAVE failed: <reason>`.
    static func failedText(_ line: String) -> String {
        if line.contains("nested virtualization") { return "Shut down Linux before creating a snapshot with nested virtualization on." }
        if line.contains("3D graphics") { return "With 3D graphics on, shut down Windows before creating a snapshot." }
        if line.contains("data disks") { return "Snapshots don’t include data disks, so shut down Windows before creating one." }
        if line.contains("Guest Tools drive") { return "The Guest Tools drive is attached. Save your work and shut down Windows before creating a snapshot." }
        if line.contains("No space left") { return "Free up space on the drive that holds the VM before creating a snapshot." }
        if line.contains("can't clone files") { return "BridgeVM couldn’t copy the disk or boot settings for a live snapshot. Check that the VM is on an APFS drive with free space." }
        return "Windows couldn’t be saved while running. Try again, or shut it down before creating a snapshot."
    }

    struct Saved {
        let id: String
        let warning: String?
    }

    /// Return the ID actually published, which can differ from the plan after a name collision.
    static func publish(plan: HvfWindowsSnapshotCommand.Plan, hasTPM: Bool) throws -> Saved {
        let files = FileManager.default, staging = stagingURL(bundle: plan.bundle)
        defer { try? files.removeItem(at: staging) }
        let tpm = staging.appendingPathComponent("tpm")
        let copies = HvfWindowsSnapshotCommand.Plan(
            executable: plan.executable, disk: staging.appendingPathComponent("disk.raw"),
            vars: staging.appendingPathComponent("vars.fd"), snapshot: plan.snapshot, vmID: plan.vmID, name: plan.name)
        var reserved: URL?, warning: String?
        var written: [URL: Expected.Sidecar] = [:]
        func move(_ source: URL, to file: URL) throws {
            try files.moveItem(at: source, to: file)
            written[file] = Expected.Sidecar(file)
        }
        do {
            // The helper outlives a killed app and publishes the snapshot, so its memory must already be beside it.
            let created = try HvfWindowsSnapshotCommand.create(plan: copies, bundle: plan.bundle,
                                                               arguments: copies.arguments(for: .create)) { claimed in
                reserved = claimed.snapshot
                if hasTPM { try move(tpm, to: tpmFile(claimed.snapshot)) }
                try move(staging.appendingPathComponent("suspend.state"), to: stateFile(claimed.snapshot))
                warning = HvfWindowsSnapshotCommand.nameCreated(claimed)
                if warning == nil, claimed.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                    let label = HvfWindowsSnapshotStore.nameFile(claimed.snapshot)
                    written[label] = Expected.Sidecar(label)
                }
            }
            return Saved(id: created.snapshot.lastPathComponent, warning: warning)
        } catch {
            // The helper can fail after it published: that snapshot keeps its memory.
            if let reserved, !files.fileExists(atPath: reserved.path) {
                // A failed helper can leave a different file at a sidecar path.
                for (file, original) in written where Expected.Sidecar(file) == original {
                    if case .file = original { unlink(file.path) }
                }
            }
            throw error
        }
    }

    /// A delete or replacement during the disk restore must not pair a different
    /// saved session with the restored disk. Check again after copying the memory.
    struct Expected: Equatable {
        enum Sidecar: Equatable {
            case absent, unavailable
            case file(device: dev_t, inode: ino_t, size: off_t, modified: Int, modifiedNS: Int, changed: Int, changedNS: Int)

            init(_ url: URL) {
                var info = stat()
                guard lstat(url.path, &info) == 0 else { self = errno == ENOENT ? .absent : .unavailable; return }
                guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { self = .unavailable; return }
                self = .file(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                             modified: info.st_mtimespec.tv_sec, modifiedNS: info.st_mtimespec.tv_nsec,
                             changed: info.st_ctimespec.tv_sec, changedNS: info.st_ctimespec.tv_nsec)
            }
        }
        let memory: Sidecar, tpm: Sidecar
        init(_ snapshot: URL) {
            memory = Sidecar(stateFile(snapshot))
            tpm = memory == .absent ? .absent : Sidecar(tpmFile(snapshot))
        }
    }

    /// A duplicate has its own TPM key, and the saved TPM state opens only with the original's. An empty memory file
    /// stays, so that restoring the snapshot says that open apps were not restored.
    static func dropMemory(bundle: URL) throws {
        let files = FileManager.default, directory = HvfWindowsSnapshotStore.directory(bundle: bundle)
        guard files.fileExists(atPath: directory.path) else { return }
        for name in try files.contentsOfDirectory(atPath: directory.path) {
            let file = directory.appendingPathComponent(name)
            if name.hasSuffix(".snapshot.tpm") { try files.removeItem(at: file) }
            if name.hasSuffix(".snapshot.state") {
                try files.removeItem(at: file)
                try Data().write(to: file)
            }
        }
    }

    static let dataDiskWarning = "Windows can’t resume with the added data disks attached. To start without saved memory, choose Discard Suspended State, then Start. This loses unsaved work, like a power loss."

    /// Once the disk has been restored, publish its saved memory last and whole.
    static func restoreMemory(snapshot: URL, bundle: URL, rollback: Bool, hasDataDisks: Bool,
                              expected: Expected? = nil) -> String? {
        let files = FileManager.default, state = stateFile(snapshot)
        let current = Expected(snapshot)
        guard expected == nil || expected == current else { return memoryLost }
        if current.memory == .absent { return nil }
        guard current.memory != .unavailable, current.tpm != .unavailable else { return memoryLost }
        let destination = HvfSuspend.stateURL(bundlePath: bundle.path)
        // A killed rollback session's copies are not the disk this memory belongs to.
        if rollback, !HvfRollback.discardCopies(bundlePath: bundle.path) {
            return "The disk was restored without saved memory. BridgeVM couldn’t clear the old temporary disk. Check for locked files or missing write access before starting."
        }
        // The name the VMM clears away at a start (saved_vm.rs staged_path).
        let staged = destination.deletingPathExtension().appendingPathExtension("saving")
        // These are file slots. Never recursively remove a folder found at either path.
        guard unlink(staged.path) == 0 || errno == ENOENT else { return memoryLost }
        do {
            try files.copyItem(at: state, to: staged)
            guard hasMemory(staged), Expected(snapshot) == current else { throw CocoaError(.fileReadCorruptFile) }
            if current.tpm != .absent {
                let tpm = savedTPM(bundle: bundle)
                let copy = tpm.appendingPathExtension(UUID().uuidString + ".saving")
                try files.copyItem(at: tpmFile(snapshot), to: copy)
                defer { unlink(copy.path) }
                guard hasMemory(copy), Expected(snapshot) == current else { throw CocoaError(.fileReadCorruptFile) }
                try DurableFile.rename(copy, to: tpm)
            }
            try files.moveItem(at: staged, to: destination)
            return hasDataDisks ? "The disk was restored. " + dataDiskWarning : nil
        } catch {
            unlink(staged.path)
            return memoryLost
        }
    }
}

extension HvfEngineSession {
    var liveSnapshotAvailable: Bool {
        config.libraryContext != nil && vmmControlAvailable && !runtimeStartupWorkerPending && pause == .running
            && !preparingSnapshot
    }

    var quickSnapshotAvailable: Bool {
        liveSnapshotAvailable && !snapshotModel.busy && pauseAvailable && restartRequest == nil
            && liveSnapshotBlocker == nil
    }

    /// What this run has that a snapshot of the running VM can't include, as a sentence.
    var liveSnapshotBlocker: String? {
        if usingNestedVirtualization { return HvfLiveSnapshot.failedText("nested virtualization") }
        if config.virtioGpu3d { return HvfLiveSnapshot.failedText("3D graphics") }
        if !config.dataDisks.isEmpty { return HvfLiveSnapshot.failedText("data disks") }
        return guestToolsDriveAttached ? HvfLiveSnapshot.failedText("Guest Tools drive") : nil
    }

    /// Save this run from the display or CLI. Never fall back to a cold snapshot if the
    /// guest shuts down before the main actor task starts.
    @discardableResult
    func takeQuickSnapshot(name: String? = nil, admit: @escaping () throws -> Void = {},
                           completion: ((Result<HvfLiveSnapshot.Saved, Error>) -> Void)? = nil) -> Task<Void, Never>? {
        guard quickSnapshotAvailable else { return nil }
        let boot = guestBoot, configuration = config
        guard let work = snapshotModel.create(run: { [self] _ in
            do {
                try admit()
                guard guestBoot == boot, liveSnapshotAvailable, pauseAvailable, restartRequest == nil,
                      !guestToolsDriveAttached, config == configuration else {
                    throw HvfWindowsSnapshotCommand.failure("The VM changed before the snapshot started. Check the VM and try again.", .live)
                }
                try checkSnapshotRegistration(configuration)
                let saved = try await createLiveSnapshot(name: name)
                completion?(.success(saved))
                return saved.warning
            } catch {
                completion?(.failure(error))
                throw error
            }
        }) else { return nil }
        quickSnapshotNotice = snapshotModel.status
        return Task {
            await work.value
            if guestBoot == boot { quickSnapshotNotice = snapshotModel.status }
        }
    }

    /// Creates a snapshot while Windows runs; a Quit waits for it as for a delete.
    func createLiveSnapshot(name: String?) async throws -> HvfLiveSnapshot.Saved {
        typealias Command = HvfWindowsSnapshotCommand
        let configuration = config
        let plan = try Command.plan(config: configuration, repoRoot: repoRoot, operation: .create, name: name)
        if let liveSnapshotBlocker { throw Command.failure(liveSnapshotBlocker, .live) }
        unreservedSnapshotOperations += 1
        var succeeded = false
        defer {
            unreservedSnapshotOperations -= 1
            library?.finishVMPreparation(succeeded: succeeded)
        }
        let boot = guestBoot
        await flushGuestWrites()
        try checkSnapshotRegistration(configuration)
        guard guestBoot == boot, config == configuration, pauseAvailable, pause == .running, restartRequest == nil else {
            throw Command.failure("The VM changed before the snapshot started. Check the VM and try again.", .live)
        }
        let staging = HvfLiveSnapshot.stagingURL(bundle: plan.bundle)
        try? FileManager.default.removeItem(at: staging)
        let reply = await saveRunningVM(to: staging)
        guard reply.hasPrefix("BVSAVE saved") else {
            try checkSnapshotRegistration(configuration)
            try? FileManager.default.removeItem(at: staging)
            append(.unknown("live snapshot: " + reply))
            throw Command.failure(discSaveFailure(reply) ?? HvfLiveSnapshot.failedText(reply), .live)
        }
        let notice = try await Task.detached { [report = snapshotModel.diskReporter()] in
            try await self.checkSnapshotRegistration(configuration)
            return try HvfHelperProcess.$diskCheck.withValue(report) {
                try HvfLiveSnapshot.publish(plan: plan, hasTPM: configuration.vtpmStateDir != nil)
            }
        }.value
        succeeded = true
        return notice
    }

    /// Restoring brings back the guest's file cache. Export and New VM start from disk alone.
    /// Ask for pending writes before SAVE, without requiring guest tools to take a snapshot.
    private func flushGuestWrites() async {
        let boot = guestBoot, log = config.runLogURL, id = UUID().uuidString
        let offset = TailOffsetReader.size(of: log) ?? 0
        let command: String
        if isLinuxGuest {
            guard linuxAgentReady else { return }
            command = "BVQGA \(id)"
            let request = "BVQGA exec \(id) 10 " + Data("sync".utf8).base64EncodedString()
            guard (try? HvfControlFileAppend.appendLine(request, to: config.ctlFilePath)) != nil else { return }
        } else {
            guard HvfDisplayDriverInstall.agentReady(self) else { return }
            command = HvfDisplayDriverInstall.encodedPowerShell("""
                $ProgressPreference = 'SilentlyContinue'
                Write-VolumeCache -DriveLetter $env:SystemDrive[0] -ErrorAction Stop
                # \(id)
                """)
            guard sendCtl(command) else { return }
        }
        let reader = HvfCommandReplyReader(command: command, offset: offset)
        let deadline = ContinuousClock.now + .seconds(10)
        while !Task.isCancelled, guestBoot == boot, pause == .running, vmmControlAvailable, ContinuousClock.now < deadline {
            if let reply = reader.readReply(from: log) {
                if reply.code != 0 { append(.unknown("live snapshot: guest disk flush failed")) }
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        append(.unknown("live snapshot: guest disk flush not confirmed"))
    }

    /// The probe's `BVSAVE` line, or a failure of the same form when the VM stops first.
    private func saveRunningVM(to folder: URL) async -> String {
        await withCheckedContinuation { continuation in
            liveSaveReply = continuation
            guard appendVMMControl("SAVE \(folder.path)") else { return liveSaveReported("BVSAVE failed: not sent") }
            // No time limit: a retry would share the folder with a save still under way, and take its answer.
            liveSaveWatch = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    if connectionState == .stopped { return liveSaveReported("BVSAVE failed: the VM stopped") }
                }
            }
        }
    }

    func liveSaveReported(_ line: String) {
        liveSaveWatch?.cancel()
        liveSaveWatch = nil
        liveSaveReply?.resume(returning: line)
        liveSaveReply = nil
    }
}
