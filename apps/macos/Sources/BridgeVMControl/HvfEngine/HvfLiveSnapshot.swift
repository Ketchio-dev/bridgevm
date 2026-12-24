import Foundation

/// A snapshot taken while Windows runs. input.ctl `SAVE <folder>` stops the VM for the seconds it takes to write
/// its memory and devices to the folder (`suspend.state`) and clone the disk and UEFI variables beside them (the
/// probe's suspend.rs); Windows then runs on while the snapshot helper makes a normal snapshot of the clones.
/// The memory, and the TPM's part of it, sit beside the snapshot as its name does. Restoring puts them where a
/// suspend does, so the next start continues Windows from that moment.
enum HvfLiveSnapshot {
    static let saveTimeout: TimeInterval = 120
    static let memoryLost = "The disk was restored, but not what Windows had open. The next start is like one after a power loss."

    static func stagingURL(bundle: URL) -> URL { bundle.appendingPathComponent("metadata/live-snapshot", isDirectory: true) }
    static func stateFile(_ snapshot: URL) -> URL { snapshot.appendingPathExtension("state") }
    static func tpmFile(_ snapshot: URL) -> URL { snapshot.appendingPathExtension("tpm") }
    /// swtpm's own name for the state that `SAVE` had it write.
    static func savedTPM(bundle: URL) -> URL { bundle.appendingPathComponent("metadata/vtpm/tpm2-00.volatilestate") }

    /// No answer, and nothing written to the memory file (saved_vm.rs staged_path) for `saveTimeout`. Much memory
    /// on a slow drive takes longer than that in all.
    static func saveStalled(staging: URL, began: Date) -> Bool {
        let file = staging.appendingPathComponent("suspend.saving").path
        let written = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
        return max(began, written ?? began).timeIntervalSinceNow < -saveTimeout
    }

    /// Why the VM can't be saved while it runs, from `BVSAVE failed: <reason>`.
    static func failedText(_ line: String) -> String {
        if line.contains("3D graphics") { return "With 3D graphics on, shut down Windows before creating a snapshot." }
        if line.contains("data disks") { return "Snapshots don’t include data disks, so shut down Windows before creating one." }
        if line.contains("Guest Tools drive") { return "Restart Windows to detach the Guest Tools drive, then create the snapshot again." }
        if line.contains("No space left") { return "Free up space on the drive that holds the VM before creating a snapshot." }
        if line.contains("can't clone files") { return "The drive that holds this VM isn’t APFS, so shut down Windows before creating a snapshot." }
        return "Windows couldn’t be saved while running. Try again, or shut it down before creating a snapshot."
    }

    /// Makes the snapshot from what `SAVE` left in the staging folder, and removes that folder.
    static func publish(plan: HvfWindowsSnapshotCommand.Plan, hasTPM: Bool) throws -> String? {
        let files = FileManager.default, staging = stagingURL(bundle: plan.bundle)
        defer { try? files.removeItem(at: staging) }
        let tpm = staging.appendingPathComponent("tpm")
        // First: a Windows restart would use it up.
        if hasTPM { try files.moveItem(at: savedTPM(bundle: plan.bundle), to: tpm) }
        let copies = HvfWindowsSnapshotCommand.Plan(
            executable: plan.executable, disk: staging.appendingPathComponent("disk.raw"),
            vars: staging.appendingPathComponent("vars.fd"), snapshot: plan.snapshot, vmID: plan.vmID, name: plan.name)
        let created = try HvfWindowsSnapshotCommand.create(plan: copies, bundle: plan.bundle,
                                                           arguments: copies.arguments(for: .create))
        do {
            if hasTPM { try files.moveItem(at: tpm, to: tpmFile(created.snapshot)) }
            try files.moveItem(at: staging.appendingPathComponent("suspend.state"), to: stateFile(created.snapshot))
        } catch {
            try? HvfWindowsSnapshotStore.delete(created.snapshot, bundle: plan.bundle)
            throw error
        }
        return HvfWindowsSnapshotCommand.nameCreated(created)
    }

    /// After the snapshot's disk is back: what the next start continues. Its state file comes last and whole.
    static func restoreMemory(snapshot: URL, bundle: URL) -> String? {
        let files = FileManager.default, state = stateFile(snapshot)
        guard files.fileExists(atPath: state.path) else { return nil }
        let destination = HvfSuspend.stateURL(bundlePath: bundle.path)
        // A killed rollback session's copies are not the disk this memory belongs to.
        HvfRollback.discardCopies(bundlePath: bundle.path)
        // The name the VMM clears away at a start (saved_vm.rs staged_path).
        let staged = destination.deletingPathExtension().appendingPathExtension("saving")
        do {
            if files.fileExists(atPath: tpmFile(snapshot).path) {
                let tpm = savedTPM(bundle: bundle)
                try? files.removeItem(at: tpm)
                try files.copyItem(at: tpmFile(snapshot), to: tpm)
            }
            try? files.removeItem(at: staged)
            try files.copyItem(at: state, to: staged)
            try files.moveItem(at: staged, to: destination)
            return nil
        } catch {
            try? files.removeItem(at: staged)
            return memoryLost
        }
    }
}

extension HvfEngineSession {
    var liveSnapshotAvailable: Bool {
        config.libraryContext != nil && !isLinuxGuest && vmmControlAvailable && !runtimeStartupWorkerPending && pause == .running
            && !preparingSnapshot
    }

    /// Creates a snapshot while Windows runs; a Quit waits for it as for a delete.
    func createLiveSnapshot(name: String?) async throws -> String? {
        typealias Command = HvfWindowsSnapshotCommand
        let plan = try Command.plan(config: config, repoRoot: repoRoot, operation: .create, name: name)
        if config.virtioGpu3d { throw Command.failure(HvfLiveSnapshot.failedText("3D graphics"), .live) }
        if !config.dataDisks.isEmpty { throw Command.failure(HvfLiveSnapshot.failedText("data disks"), .live) }
        snapshotDeletions += 1
        var succeeded = false
        defer {
            snapshotDeletions -= 1
            library?.finishVMPreparation(succeeded: succeeded)
        }
        let staging = HvfLiveSnapshot.stagingURL(bundle: plan.bundle)
        try? FileManager.default.removeItem(at: staging)
        let reply = await saveRunningVM(to: staging)
        guard reply.hasPrefix("BVSAVE saved") else {
            try? FileManager.default.removeItem(at: staging)
            append(.unknown("live snapshot: " + reply))
            throw Command.failure(HvfLiveSnapshot.failedText(reply), .live)
        }
        let hasTPM = config.vtpmStateDir != nil
        let notice = try await Task.detached { try HvfLiveSnapshot.publish(plan: plan, hasTPM: hasTPM) }.value
        succeeded = true
        return notice
    }

    /// The probe's `BVSAVE` line, or a failure of the same form when none comes.
    private func saveRunningVM(to folder: URL) async -> String {
        await withCheckedContinuation { continuation in
            liveSaveReply = continuation
            guard appendVMMControl("SAVE \(folder.path)") else { return liveSaveReported("BVSAVE failed: not sent") }
            let began = Date()
            liveSaveTimeout = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    if connectionState == .stopped || HvfLiveSnapshot.saveStalled(staging: folder, began: began) {
                        return liveSaveReported("BVSAVE failed: no answer")
                    }
                }
            }
        }
    }

    func liveSaveReported(_ line: String) {
        liveSaveTimeout?.cancel()
        liveSaveTimeout = nil
        liveSaveReply?.resume(returning: line)
        liveSaveReply = nil
    }
}
