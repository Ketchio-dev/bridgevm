import Foundation

/// Import a standalone RAW backup into a fresh slot. Never attach the user's file in place.
private enum DataDiskImport {
    struct Refusal: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    static let chooseRAW = "Choose a standalone .raw data disk with whole 512-byte sectors. For a VM’s system disk, use New VM instead."

    final class Staging: Sendable {
        let work: URL, identity: NativeRuntimeFileIdentity
        var selected: URL { work.appendingPathComponent("selected", isDirectory: true) }
        var disk: URL { selected.appendingPathComponent("disk.raw") }
        var owned: Bool { NativeRuntimeFileIdentity(directoryAt: work.path) == identity }

        init(in directory: URL) throws {
            work = directory.appendingPathComponent(".bridgevm-import-" + UUID().uuidString, isDirectory: true)
            guard mkdir(work.path, S_IRWXU) == 0 else { throw DurableFile.posixError() }
            guard let id = NativeRuntimeFileIdentity(directoryAt: work.path) else { throw CocoaError(.fileWriteUnknown) }
            identity = id
        }
        deinit { if owned { try? FileManager.default.removeItem(at: work) } }
    }

    static func copy(_ source: URL, into folder: URL, repo: URL) throws -> Staging {
        typealias Media = HvfWindowsSnapshotCommand
        guard source.isFileURL, source.pathExtension.lowercased() == "raw", Media.regularFile(source),
              let size = HvfDataDisks.bytes(source), size > 0, size.isMultiple(of: 512),
              HvfImportedDiskFormat.detect(path: source.path) == nil else { throw Refusal(chooseRAW) }
        if HvfMediaSourceHolder.othersHaveOpen(source.path) {
            throw Refusal("Close the app using this data disk, then import it again.")
        }
        if HvfImportSpace.tooLittle(disk: source, into: folder, available: HvfImportSpace.available) {
            throw Refusal("Free up space on the VM’s drive, then try importing the data disk again.")
        }
        let staging = try Staging(in: folder)
        let selected = staging.selected
        try HvfMediaImportHelper.invoke(Media.helper(in: repo), arguments: ["import-disk", source.path, selected.path])
        let disk = staging.disk
        guard staging.owned,
              !FileManager.default.fileExists(atPath: selected.appendingPathComponent("vars.fd").path),
              Media.regularFile(disk), HvfDataDisks.bytes(disk) == size else { throw Refusal(chooseRAW) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: disk.path)
        // A fully sparse image looks like Add Disk's brand new disk. Write back its first
        // sector unchanged so even older versions won't ask Windows to auto-format the copy.
        if HvfDataDisks.isUnwritten(disk) {
            let file = try FileHandle(forUpdating: disk)
            defer { try? file.close() }
            guard let sector = try file.read(upToCount: 512), sector.count == 512 else { throw Refusal(chooseRAW) }
            try file.seek(toOffset: 0)
            try file.write(contentsOf: sector)
            try file.synchronize()
            guard !HvfDataDisks.isUnwritten(disk) else { throw Refusal("For a blank disk, use Add Disk instead.") }
        }
        if HvfHelperProcess.cancelHandle?.isCancelled == true { throw HvfHelperProcess.Cancelled(signal: SIGTERM) }
        return staging
    }
}

extension HvfEngineSession {
    @discardableResult
    func importDataDisk(_ source: URL, for saved: VMConfig,
                        publish: @escaping RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> Task<Void, Never>? {
        guard dataDiskImport == nil, dataDiskExport == nil else { return nil }
        let names = HvfDataDisks.names(saved.dataDisks)
        guard config.libraryContext?.config == saved, !storageRegistrationChanged, names.count < HvfDataDisks.maximum else {
            dataDiskTransferStatus = Self.refreshStorage
            return nil
        }
        let name = HvfDataDisks.nextName(saved: names, bundlePath: saved.bundlePath)
        let target = HvfDataDisks.url(name, bundlePath: saved.bundlePath)
        let directory = target.deletingLastPathComponent()
        guard let disks = NativeRuntimeFileIdentity(directoryAt: directory.path), HvfWindowsSnapshotCommand.canonical(directory) else {
            dataDiskTransferStatus = HvfDataDisks.unavailable
            return nil
        }
        guard machineSettingsEditable, let reservation = reserveRuntimeMutation(kind: .dataDiskImport) else {
            dataDiskTransferStatus = isSuspended ? resumeFirstNotice : guestText(HvfDataDisks.stopFirst)
            return nil
        }
        let handle = HvfHelperProcess.CancelHandle(), repo = repoRoot
        dataDiskImport = handle
        dataDiskTransferStatus = "Importing data disk…"
        return Task {
            var succeeded = false
            defer {
                finishRuntimeMutation(reservation)
                dataDiskImport = nil
                library?.finishVMPreparation(succeeded: succeeded)
            }
            do {
                guard validateRuntimeMutation(reservation), !storageRegistrationChanged else { throw DataDiskImport.Refusal(Self.refreshStorage) }
                let staged = try await Task.detached(priority: .utility) {
                    try reservation.checkEffect()
                    return try HvfHelperProcess.$cancelHandle.withValue(handle) {
                        try DataDiskImport.copy(source, into: directory, repo: repo)
                    }
                }.value
                if handle.isCancelled { throw HvfHelperProcess.Cancelled(signal: SIGTERM) }
                guard validateRuntimeMutation(reservation), !storageRegistrationChanged,
                      NativeRuntimeFileIdentity(directoryAt: directory.path) == disks,
                      staged.owned, HvfWindowsSnapshotCommand.regularFile(staged.disk) else { throw DataDiskImport.Refusal(Self.refreshStorage) }
                try FileManager.default.moveItem(at: staged.disk, to: target)
                guard let created = HvfDataDisks.removal(at: target), created != .forget else { throw CocoaError(.fileWriteUnknown) }
                do { try VMRegistrationWriter.syncParentDirectory(directory) } catch {
                    if HvfDataDisks.removal(at: target) == created { unlink(target.path) }
                    throw error
                }
                // No actor hop between releasing the copy reservation and the ordinary Add Disk save.
                finishRuntimeMutation(reservation)
                let warning = attachDataDisk(name, at: target, identity: created, after: names, publish: publish)
                succeeded = warning == nil
                dataDiskTransferStatus = warning ?? "Imported \(name). The original file stays in place."
            } catch is HvfHelperProcess.Cancelled {
                dataDiskTransferStatus = "Data disk import canceled."
            } catch let error as DataDiskImport.Refusal {
                dataDiskTransferStatus = error.errorDescription
            } catch {
                dataDiskTransferStatus = "Couldn’t import this disk. Check that it isn’t in use and that the VM’s drive has enough space."
            }
        }
    }
}
