import Darwin
import Foundation

/// A pending record alone never proves that either copy is complete; only its `whole` folder does,
/// and only while that folder is still the one at its path.
enum VMRelocationJournal {
    struct Record: Codable {
        let schema: String
        let original: VMConfig
        let destination: VMConfig
        let copyID: UUID?
        let source: Folder?
        /// Missing in records from older versions, and when nothing can be proved.
        var whole: Whole?
    }

    /// The folder nothing has been removed from. Replaced on disk before a move, or its undo, starts
    /// removing the other one.
    struct Whole: Codable {
        enum Place: String, Codable {
            case original, destination
            /// Within one volume the folder itself is renamed, so it is whole wherever it is.
            case either
        }
        let place: Place
        let folder: Folder
    }

    struct Folder: Codable, Equatable {
        let volume: String
        let inode: UInt64

        init?(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  let uuid = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            else { return nil }
            volume = uuid
            inode = info.st_ino
        }
    }

    static func url(_ config: VMConfig, rootURL: URL) -> URL {
        rootURL.appendingPathComponent(config.slug, isDirectory: true)
            .appendingPathComponent(".relocation-pending.json")
    }

    static func isPending(_ config: VMConfig, rootURL: URL) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url(config, rootURL: rootURL).path)
            return true
        } catch {
            let error = error as NSError
            return !(error.domain == NSCocoaErrorDomain &&
                (error.code == CocoaError.fileNoSuchFile.rawValue ||
                 error.code == CocoaError.fileReadNoSuchFile.rawValue))
        }
    }

    /// A second app opening the same library must not recover a copy still being written.
    static func lock(_ config: VMConfig, rootURL: URL) -> Int32? {
        let entry = rootURL.appendingPathComponent(config.slug)
        let fd = open(entry.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return fd
    }

    /// `copying`: whether the move copies and then removes, or renames. Nil records no proof.
    static func begin(original: VMConfig, moved: VMConfig, rootURL: URL, copyID: UUID = UUID(),
                      copying: Bool? = nil) throws -> URL {
        let recordURL = url(original, rootURL: rootURL)
        let directory = recordURL.deletingLastPathComponent()
        let fm = FileManager.default
        guard !isPending(original, rootURL: rootURL),
              VMRelocationPaths.isSafe(source: URL(fileURLWithPath: original.bundlePath), destination: directory),
              VMRelocationPaths.isSafe(source: URL(fileURLWithPath: moved.bundlePath), destination: directory),
              try fm.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileWriteUnknown)
        }
        let source = Folder(original.bundlePath)
        var record = Record(schema: "bridgevm.relocation-pending.v1", original: original, destination: moved,
                            copyID: copyID, source: source)
        if let copying, let source {
            let parent = URL(fileURLWithPath: moved.bundlePath).deletingLastPathComponent().resolvingSymlinksInPath()
            if copying {
                record.whole = Whole(place: .original, folder: source)
            } else if Folder(parent.path)?.volume == source.volume {
                // Otherwise FileManager may copy and remove instead of renaming.
                record.whole = Whole(place: .either, folder: source)
            }
        }
        try VMRelocationRecordWriter.write(JSONEncoder().encode(record), to: recordURL)
        return recordURL
    }

    /// Call once the folder at `place` is on its drive and before anything is removed from the other one.
    static func markWhole(_ place: Whole.Place, at bundle: URL, in recordURL: URL) throws {
        var record = try JSONDecoder().decode(Record.self, from: DurableFile.read(recordURL))
        record.whole = Folder(bundle.path).map { Whole(place: place, folder: $0) }
        try DurableFile.write(JSONEncoder().encode(record), to: recordURL)
        _ = chmod(recordURL.path, 0o600)
    }
}

extension VMRelocationJournal {
    struct Recovery {
        let config: VMConfig
        /// What the move left behind, if it can be seen.
        let leftover: URL?
        let message: String
    }

    static func recoveryIssue(_ config: VMConfig, rootURL: URL) -> String {
        let fallback = "BridgeVM couldn’t confirm the move. Reconnect both drives, then press Command-K and choose Refresh Library. If this warning remains, keep both folders and check them in Finder against a backup."
        guard let record = record(slug: config.slug, rootURL: rootURL) else { return fallback }
        return fallback + "\nOriginal folder: " + record.original.bundlePath +
            "\nNew folder: " + record.destination.bundlePath
    }

    static func unfinishedCopy(of destination: String, id: UUID? = nil) -> URL {
        URL(fileURLWithPath: destination + (id.map { "." + $0.uuidString } ?? "") + ".unfinished", isDirectory: true)
    }

    /// Lists the folder the record proves whole and leaves every other folder alone: it may be the only
    /// other copy, or now contain other files.
    static func recover(_ config: VMConfig, rootURL: URL) -> Recovery? {
        guard let fd = lock(config, rootURL: rootURL) else { return nil }
        defer { close(fd) }
        guard let record = record(slug: config.slug, rootURL: rootURL) else { return nil }
        guard let whole = record.whole else { return recoverCopy(config, record: record, rootURL: rootURL) }
        let moved: Bool
        if whole.place != .destination, Folder(record.original.bundlePath) == whole.folder {
            moved = false
        } else if whole.place != .original, Folder(record.destination.bundlePath) == whole.folder {
            moved = true
        } else { return nil }
        var registered = record.destination
        registered.id = config.slug
        var chosen = moved ? record.destination : record.original
        chosen.id = config.slug
        // vm.json names either folder, depending on how far the move got. Anything else is a later change.
        guard config == record.original || config == registered,
              VMLibrary.isCurrentRegistration(config, rootURL: rootURL),
              VMRelocationReferences.permits(chosen, rootURL: rootURL),
              chosen == config || VMLibrary.save(chosen, rootURL: rootURL),
              unlink(url(config, rootURL: rootURL).path) == 0 else { return nil }
        let other = moved ? record.original.bundlePath : record.destination.bundlePath
        let leftovers = [record.copyID.map { unfinishedCopy(of: other, id: $0) }, URL(fileURLWithPath: other)]
            .compactMap { $0 }.filter { !VMRelocationRecovery.isAbsent($0.path) }
        var message = moved
            ? "BridgeVM was interrupted while moving “\(config.displayName)”. The VM is complete in its new folder: \(chosen.bundlePath)"
            : "Moving “\(config.displayName)” didn’t finish. It’s still in its original folder. You can move it again."
        for leftover in leftovers {
            message += "\nBridgeVM didn’t remove this folder, which may be incomplete: \(leftover.path)"
        }
        return Recovery(config: chosen, leftover: leftovers.first, message: message)
    }

    /// Records without proof: only this move’s staging name shows that the final rename and source removal
    /// haven’t happened.
    private static func recoverCopy(_ config: VMConfig, record: Record, rootURL: URL) -> Recovery? {
        guard record.original == config,
              let source = record.source, source == Folder(config.bundlePath), let id = record.copyID,
              VMRelocationRecovery.isAbsent(record.destination.bundlePath) else { return nil }
        let copy = unfinishedCopy(of: record.destination.bundlePath, id: id)
        var info = stat()
        guard lstat(copy.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              VMLibrary.isCurrentRegistration(config, rootURL: rootURL),
              VMRelocationReferences.permits(config, rootURL: rootURL),
              unlink(url(config, rootURL: rootURL).path) == 0 else { return nil }
        let message = "Moving “\(config.displayName)” didn’t finish. It’s still in its original folder. You can move it again.\nBridgeVM left the unfinished copy here: \(copy.path)"
        return Recovery(config: config, leftover: copy, message: message)
    }

    private static func record(slug: String, rootURL: URL) -> Record? {
        let recordURL = rootURL.appendingPathComponent(slug, isDirectory: true).appendingPathComponent(".relocation-pending.json")
        guard let data = try? DurableFile.read(recordURL, maximumBytes: 1_048_576),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.schema == "bridgevm.relocation-pending.v1",
              record.original.slug == slug, record.destination.slug == slug,
              displayable(record.original.bundlePath), displayable(record.destination.bundlePath) else { return nil }
        return record
    }

    private static func displayable(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= 4096 &&
            path.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

enum VMRelocationRecordWriter {
    static func write(_ data: Data, to url: URL) throws {
        try VTPMStateSecurity.createPrivateFile(data, at: url)
        let parent = url.deletingLastPathComponent()
        let descriptor = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
