import Foundation

/// The VM's data disks: raw files `disks/data-<n>.raw` in its folder, named in vm.json, that Windows
/// gets as extra drives (NVMe namespaces, `--helper-data-disk`). They live in the folder so that
/// duplicating, moving and deleting the VM take them along. Snapshots hold only the Windows disk.
///
/// A new disk is blank, which File Explorer does not show, so at the next Guest Tools start the app
/// has Windows format it. Only a file nothing was ever written to (no allocated blocks on the Mac)
/// that Windows also finds without a partition table is formatted.
enum HvfDataDisks {
    /// The VMM's limit (nvme/namespace.rs MAX_DATA_DISKS).
    static let maximum = 8
    static let sizeRange = 1...8192
    static let stopFirst = "Shut down Windows before adding or removing a disk."
    static let formatTimeout: TimeInterval = 180

    /// vm.json can be hand-edited: a name that isn't one of this VM's own files is left out.
    static func names(_ saved: [String]?) -> [String] {
        var seen = Set<String>()
        return (saved ?? []).filter { $0.wholeMatch(of: #/data-[0-9]{1,4}\.raw/#) != nil && seen.insert($0).inserted }
    }

    static func url(_ name: String, bundlePath: String) -> URL {
        URL(fileURLWithPath: bundlePath).appendingPathComponent("disks/" + name)
    }

    /// Skip unregistered entries too. A dangling link occupies its name even with the drive offline.
    static func nextName(saved: [String], bundlePath: String) -> String {
        var number = 1, info = stat()
        while saved.contains("data-\(number).raw")
            || lstat(url("data-\(number).raw", bundlePath: bundlePath).path, &info) == 0 { number += 1 }
        return "data-\(number).raw"
    }

    /// On a sparse volume, the file takes Mac space only as the guest writes. Never replaces a file.
    @discardableResult
    static func create(at url: URL, gib: Int) throws -> Removal {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DurableFile.posixError() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        // Asked again after sizing: an empty file on exFAT has a placeholder inode until it gets space.
        func identity() throws -> Removal {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw DurableFile.posixError() }
            return .trash(info.st_dev, info.st_ino)
        }
        do {
            try file.truncate(atOffset: UInt64(gib) << 30)
            try file.synchronize()
            return try identity()
        } catch {
            if let created = try? identity(), removal(at: url) == created { unlink(url.path) }
            throw error
        }
    }

    static func isUnwritten(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_size > 0 && info.st_blocks == 0
    }

    enum Removal: Equatable { case trash(dev_t, ino_t), forget }

    /// A disconnected drive is not evidence that one disk is gone. A link is itself a trashable item.
    static func removal(at url: URL) -> Removal? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return .trash(info.st_dev, info.st_ino) }
        guard errno == ENOENT, lstat(url.deletingLastPathComponent().path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return .forget
    }

    static let unavailable = "Reconnect the VM’s drive and check its disks folder, then try again."

    static func bytes(_ url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? UInt64
    }

    /// The VMM's `BVDATADISK attached: <path> (NSID <n>)`.
    static func attached(_ line: String) -> (path: String, nsid: Int)? {
        guard let match = line.trimmingCharacters(in: .whitespacesAndNewlines)
            .wholeMatch(of: #/BVDATADISK attached: (.+) \(NSID ([0-9]+)\)/#), let nsid = Int(match.2) else { return nil }
        return (String(match.1), nsid)
    }

    /// `BVDATADISK off: <path>: <reason>`: Windows runs without that disk.
    static func offNotice(_ line: String) -> String? {
        guard let match = line.firstMatch(of: #/^BVDATADISK off: .*/data-([0-9]+)\.raw: /#) else { return nil }
        return "Windows started without data disk \(match.1) because its file is missing or in use. Shut down Windows, then check the disk in Settings."
    }

    /// Formats the disks with these NSIDs that have no partition table, and prints one
    /// `BVDATAFORMAT ok <letter>` or `BVDATAFORMAT failed <detail>` line for each. Windows'
    /// unique ID for it is the namespace's NGUID, "BridgeVM-NVMeNS" and the byte '0' + NSID (nvme/namespace.rs).
    static func formatCommand(nsids: [Int]) -> String {
        let ids = nsids.map { "'eui.427269646765564D2D4E564D654E53\(String(0x30 + $0, radix: 16, uppercase: true))'" }.joined(separator: ",")
        let script = """
            $ErrorActionPreference = 'Stop'
            Get-Disk | Where-Object { @(\(ids)) -contains $_.UniqueId -and $_.PartitionStyle -eq 'RAW' } | ForEach-Object {
              try {
                if ($_.IsOffline) { $_ | Set-Disk -IsOffline $false }
                if ($_.IsReadOnly) { $_ | Set-Disk -IsReadOnly $false }
                Initialize-Disk -Number $_.Number -PartitionStyle GPT
                $p = New-Partition -DiskNumber $_.Number -UseMaximumSize
                $p | Format-Volume -FileSystem NTFS -NewFileSystemLabel Data -Confirm:$false | Out-Null
                $p | Add-PartitionAccessPath -AssignDriveLetter
                'BVDATAFORMAT ok ' + ($p | Get-Partition).DriveLetter
              } catch { 'BVDATAFORMAT failed ' + (($_.Exception.Message -replace '\\s+', ' ').Trim()) }
            }
            """
        let encoded = Data(script.utf16.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] }).base64EncodedString()
        return "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand \(encoded)"
    }

    /// What the replies mean for the user; nil when Windows formatted nothing.
    static func formatNotice(reply: String) -> String? {
        let lines = reply.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let letters = lines.compactMap { $0.wholeMatch(of: #/BVDATAFORMAT ok ([A-Z])/#).map { "\($0.1):" } }
        if lines.contains(where: { $0.hasPrefix("BVDATAFORMAT failed") }) {
            return "Windows couldn’t format the new disk. Open Disk Management in Windows to set it up."
        }
        guard !letters.isEmpty else { return nil }
        return letters.count == 1 ? "The new disk is ready in Windows as drive \(letters[0])"
            : "The new disks are ready in Windows as drives \(letters.joined(separator: ", "))"
    }
}

extension HvfEngineSession {
    /// Creates a blank disk and saves it in vm.json; returns a message only when something went wrong.
    func addDataDisk(gib: Int, publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> String? {
        guard let saved = config.libraryContext?.config else { return nil }
        guard machineSettingsEditable else { return isSuspended ? resumeFirstNotice : settingsWait(guestText(HvfDataDisks.stopFirst)) }
        guard HvfDataDisks.sizeRange.contains(gib) else {
            return "Enter a size from \(HvfDataDisks.sizeRange.lowerBound) to \(HvfDataDisks.sizeRange.upperBound) GiB."
        }
        let names = HvfDataDisks.names(saved.dataDisks)
        guard names.count < HvfDataDisks.maximum else { return "A VM can have up to \(HvfDataDisks.maximum) data disks." }
        let name = HvfDataDisks.nextName(saved: names, bundlePath: saved.bundlePath)
        let url = HvfDataDisks.url(name, bundlePath: saved.bundlePath)
        if let problem = HvfImportSpace.blankDiskRefusal(gib: gib, into: url.deletingLastPathComponent()) { return problem }
        let created: HvfDataDisks.Removal
        do { created = try HvfDataDisks.create(at: url, gib: gib) } catch {
            NSLog("Data disk: couldn’t create %@: %@", url.path, String(describing: error))
            return "Couldn’t create the disk. Make sure the drive that holds this VM is connected and has free space, then try again."
        }
        return attachDataDisk(name, at: url, identity: created, after: names, publish: publish)
    }

    /// The file was created by Add Disk or copied by Import Disk. Roll back only that file.
    func attachDataDisk(_ name: String, at url: URL, identity created: HvfDataDisks.Removal,
                        after names: [String], publish: RegistrationPublish) -> String? {
        let message = saveLibraryPreference("Data disks", machine: true, publish: { bytes, registration in
            guard HvfDataDisks.removal(at: url) == created else { return .notPublished(CocoaError(.fileNoSuchFile)) }
            return publish(bytes, registration)
        }) { $0.dataDisks = names + [name] }
        if !HvfDataDisks.names(config.libraryContext?.config.dataDisks).contains(name),
           HvfDataDisks.removal(at: url) == created {
            unlink(url.path)
        }
        return message
    }

    /// Recheck the action the user confirmed. Forget never moves a file, even if it comes back.
    func removeDataDisk(_ name: String, action: HvfDataDisks.Removal,
                        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) },
                        trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) -> String? {
        guard let saved = config.libraryContext?.config else { return nil }
        guard machineSettingsEditable else { return isSuspended ? resumeFirstNotice : settingsWait(guestText(HvfDataDisks.stopFirst)) }
        let names = HvfDataDisks.names(saved.dataDisks)
        guard names.contains(name) else { return nil }
        let url = HvfDataDisks.url(name, bundlePath: saved.bundlePath)
        guard let current = HvfDataDisks.removal(at: url) else { return HvfDataDisks.unavailable }
        guard current == action else {
            if current != .forget && action != .forget {
                return "“\(name)” was replaced. Check the file in Finder before removing the disk."
            }
            return current == .forget
                ? "BridgeVM can’t find “\(name)”. Reconnect the VM’s drive or restore the file to the VM’s disks folder, then try again."
                : "“\(name)” is back. BridgeVM kept the disk attached."
        }
        let left = names.filter { $0 != name }
        let message = saveLibraryPreference("Data disks", machine: true, publish: publish) { $0.dataDisks = left.isEmpty ? nil : left }
        guard action != .forget, !HvfDataDisks.names(config.libraryContext?.config.dataDisks).contains(name) else { return message }
        guard HvfDataDisks.removal(at: url) == action else {
            return "Removed the disk from this VM, but its file changed or disappeared. Check the VM’s disks folder in Finder."
        }
        do { try trash(url) } catch {
            return "Removed the disk from this VM, but couldn’t move its file to the Trash. It’s still at \(url.path)."
        }
        return message
    }

    func dataDiskReported(_ line: String) {
        if let disk = HvfDataDisks.attached(line) { attachedDataDisks[disk.path] = disk.nsid }
        if let notice = HvfDataDisks.offNotice(line) { dataDiskNotice = guestText(notice) }
    }

    /// At every Guest Tools start: have Windows format the attached disks nothing was ever written to.
    @discardableResult
    func formatNewDataDisks(runner: HvfDisplayDriverInstall.Runner? = nil) -> Task<Void, Never>? {
        guard !isLinuxGuest else { return nil }
        let blank = attachedDataDisks.filter { HvfDataDisks.isUnwritten(URL(fileURLWithPath: $0.key)) }.map(\.value).sorted()
        guard !blank.isEmpty, !dataDiskFormatInFlight else { return nil }
        dataDiskFormatInFlight = true
        let run = runner ?? { [weak self] command, timeout in
            guard let self else { return ("", -1) }
            return await HvfDisplayDriverInstall.runInGuest(command, session: self, timeout: timeout)
        }
        return Task { @MainActor in
            let reply = await run(HvfDataDisks.formatCommand(nsids: blank), HvfDataDisks.formatTimeout)
            dataDiskFormatInFlight = false
            if let notice = HvfDataDisks.formatNotice(reply: reply.output) { dataDiskNotice = notice }
        }
    }
}
