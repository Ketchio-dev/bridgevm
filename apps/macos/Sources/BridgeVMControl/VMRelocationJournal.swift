import Darwin
import Foundation

/// A pending record is recovery evidence, never proof that either copy is complete.
enum VMRelocationJournal {
    struct Record: Codable {
        let schema: String
        let original: VMConfig
        let destination: VMConfig
        let copyID: UUID?
        let source: Folder?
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

    static func begin(original: VMConfig, moved: VMConfig, rootURL: URL, copyID: UUID = UUID()) throws -> URL {
        let recordURL = url(original, rootURL: rootURL)
        let directory = recordURL.deletingLastPathComponent()
        let fm = FileManager.default
        guard !isPending(original, rootURL: rootURL),
              VMRelocationPaths.isSafe(source: URL(fileURLWithPath: original.bundlePath), destination: directory),
              VMRelocationPaths.isSafe(source: URL(fileURLWithPath: moved.bundlePath), destination: directory),
              try fm.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileWriteUnknown)
        }
        let record = Record(schema: "bridgevm.relocation-pending.v1", original: original, destination: moved,
                            copyID: copyID, source: Folder(original.bundlePath))
        try VMRelocationRecordWriter.write(JSONEncoder().encode(record), to: recordURL)
        return recordURL
    }
}

extension VMRelocationJournal {
    static func recoveryIssue(_ config: VMConfig, rootURL: URL) -> String {
        let fallback = "BridgeVM couldn’t confirm the move. Reconnect both drives, then press Command-K and choose Refresh Library. If this warning remains, keep both folders and check them in Finder against a backup."
        guard let record = record(slug: config.slug, rootURL: rootURL) else { return fallback }
        return fallback + "\nOriginal folder: " + record.original.bundlePath +
            "\nNew folder: " + record.destination.bundlePath
    }

    static func unfinishedCopy(of destination: String, id: UUID? = nil) -> URL {
        URL(fileURLWithPath: destination + (id.map { "." + $0.uuidString } ?? "") + ".unfinished", isDirectory: true)
    }

    /// Only this move’s staging name proves that the final rename and source removal haven’t happened.
    /// Leave the staging folder alone: it may now contain other files.
    static func recoverCopy(_ config: VMConfig, rootURL: URL) -> (copy: URL, message: String)? {
        guard let fd = lock(config, rootURL: rootURL) else { return nil }
        defer { close(fd) }
        guard let record = record(slug: config.slug, rootURL: rootURL), record.original == config,
              let source = record.source, source == Folder(config.bundlePath), let id = record.copyID,
              VMRelocationRecovery.isAbsent(record.destination.bundlePath) else { return nil }
        let copy = unfinishedCopy(of: record.destination.bundlePath, id: id)
        var info = stat()
        guard lstat(copy.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              VMLibrary.isCurrentRegistration(config, rootURL: rootURL),
              VMRelocationReferences.permits(config, rootURL: rootURL),
              unlink(url(config, rootURL: rootURL).path) == 0 else { return nil }
        let message = "Moving “\(config.displayName)” didn’t finish. It’s still in its original folder. You can move it again.\nBridgeVM left the unfinished copy here: \(copy.path)"
        return (copy, message)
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
