import Darwin
import Foundation

/// A pending record is recovery evidence, never proof that either copy is complete.
enum VMRelocationJournal {
    struct Record: Codable {
        let schema: String
        let original: VMConfig
        let destination: VMConfig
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

    static func begin(original: VMConfig, moved: VMConfig, rootURL: URL) throws -> URL {
        let recordURL = url(original, rootURL: rootURL)
        let directory = recordURL.deletingLastPathComponent()
        let fm = FileManager.default
        guard !isPending(original, rootURL: rootURL),
              VMRelocationPaths.isSafe(source: URL(fileURLWithPath: original.bundlePath), destination: directory),
              VMRelocationPaths.isSafe(source: URL(fileURLWithPath: moved.bundlePath), destination: directory),
              try fm.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileWriteUnknown)
        }
        let record = Record(schema: "bridgevm.relocation-pending.v1", original: original, destination: moved)
        try VMRelocationRecordWriter.write(JSONEncoder().encode(record), to: recordURL)
        return recordURL
    }
}

extension VMRelocationJournal {
    static func recoveryIssue(_ config: VMConfig, rootURL: URL) -> String {
        let fallback = "BridgeVM found a move that didn’t finish, so either copy of this VM may be missing files. Check both folders in Finder before you open it."
        guard let record = record(slug: config.slug, rootURL: rootURL) else { return fallback }
        return fallback + "\nOriginal folder: " + record.original.bundlePath +
            "\nNew folder: " + record.destination.bundlePath
    }

    static func unfinishedCopy(of destination: String) -> URL {
        URL(fileURLWithPath: destination + ".unfinished", isDirectory: true)
    }

    /// At app start: BridgeVM quit or died while it copied a VM to another drive. The unfinished copy shows
    /// that the original was not touched, so the VM stays where it was and the copy goes.
    static func undoInterruptedCopies(rootURL: URL, fileManager fm: FileManager = .default) -> [VMLibraryIssue] {
        ((try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)) ?? []).compactMap { entry in
            guard let record = record(slug: entry.lastPathComponent, rootURL: rootURL) else { return nil }
            let copy = unfinishedCopy(of: record.destination.bundlePath)
            guard fm.fileExists(atPath: copy.path),
                  VMRelocationRecovery.configuration(original: record.original, moved: record.destination,
                                                     fileManager: fm) == record.original,
                  (try? fm.removeItem(at: url(record.original, rootURL: rootURL))) != nil else { return nil }
            let removed = (try? fm.removeItem(at: copy)) != nil
            return VMLibraryIssue(entry, message: "Moving “\(record.original.displayName)” didn’t finish, so it is still in its original folder. You can move it again."
                + (removed ? "" : "\nDelete the unfinished copy in Finder: \(copy.path)"))
        }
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
