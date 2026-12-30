import Foundation

/// Names are display text in a sibling file, never part of a snapshot path or its helper format.
enum HvfWindowsSnapshotStore {
    struct Entry: Identifiable, Equatable {
        let url: URL
        let date: Date
        let name: String?
        /// A nonempty memory file is present. Resume can still fail.
        var live = false
        var hardware: HvfSavedHardware? = nil
        var id: String { url.lastPathComponent }
        var label: String {
            let dateText = HvfWindowsSnapshotModel.dateText(date)
            return name.map { "\($0) · \(dateText)" } ?? dateText
        }
    }

    static func directory(bundle: URL) -> URL {
        bundle.appendingPathComponent("metadata/snapshots", isDirectory: true)
    }

    static func nameFile(_ snapshot: URL) -> URL { snapshot.appendingPathExtension("name") }

    static func list(bundle: URL, fileManager: FileManager = .default) -> [Entry] {
        (try? inventory(bundle: bundle, fileManager: fileManager)) ?? []
    }

    /// A disconnected drive needs a different message from a VM with no snapshots yet.
    static func availableEntries(_ bundle: URL) -> [Entry]? {
        guard FileManager.default.isReadableFile(atPath: bundle.path) else { return nil }
        return try? inventory(bundle: bundle)
    }

    /// The CLI must distinguish an absent snapshots folder from one it couldn't read.
    static func inventory(bundle: URL, fileManager: FileManager = .default) throws -> [Entry] {
        let directory = directory(bundle: bundle)
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            if errno == ENOENT { return [] }
            throw CocoaError(.fileReadUnknown)
        }
        guard info.st_mode & S_IFMT == S_IFDIR, HvfWindowsSnapshotCommand.canonical(directory) else {
            throw HvfWindowsSnapshotCommand.failure("The snapshots folder is unsafe.", .unsafeFolder)
        }
        let children = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return children.compactMap { child -> Entry? in
            let url = directory.appendingPathComponent(child.lastPathComponent).standardizedFileURL
            guard url.pathExtension == "snapshot", (try? validatedTarget(url, bundle: bundle)) != nil,
                  HvfWindowsSnapshotCommand.regularFile(url.appendingPathComponent("manifest.json")),
                  let manifestDate = try? url.appendingPathComponent("manifest.json")
                    .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
            let date = timestamp(url.lastPathComponent) ?? manifestDate
            let sidecar = nameFile(url)
            let name = (HvfWindowsSnapshotCommand.regularFile(sidecar)
                ? try? String(contentsOf: sidecar, encoding: .utf8) : nil)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let state = HvfLiveSnapshot.stateFile(url)
            let live = HvfLiveSnapshot.hasMemory(state)
            return Entry(url: url, date: date, name: name?.isEmpty == false ? name : nil,
                         live: live, hardware: live ? HvfSavedHardware.read(state) : nil)
        }.sorted { $0.date == $1.date ? $0.id > $1.id : $0.date > $1.date }
    }

    /// Timestamped snapshots keep their creation order when files are copied or touched.
    static func timestamp(_ filename: String) -> Date? {
        guard filename.range(of: #"^[0-9]{8}-[0-9]{6}\.snapshot$"#, options: .regularExpression) != nil else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.isLenient = false
        return formatter.date(from: String(filename.prefix(15)))
    }

    /// Move forward one second on a collision, keeping the UTC filename contract even for rapid clicks.
    static func nextURL(bundle: URL, now: Date = Date(), occupied: Set<String>) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        var date = now
        while true {
            let name = formatter.string(from: date) + ".snapshot"
            if !occupied.contains(name), !occupied.contains(name + ".name"), !occupied.contains(name + ".state"),
               !occupied.contains(name + ".tpm"), !occupied.contains(".\(name).staging") {
                return directory(bundle: bundle).appendingPathComponent(name)
            }
            date = date.addingTimeInterval(1)
        }
    }

    /// Only an existing, non-symlink direct child of this VM's canonical snapshot directory is mutable.
    static func validatedTarget(_ target: URL, bundle: URL) throws -> URL {
        let directory = directory(bundle: bundle).standardizedFileURL
        let target = target.standardizedFileURL
        let unsafe = HvfWindowsSnapshotCommand.failure("snapshot target is outside its directory or unsafe", .unsafeFolder)
        guard target.deletingLastPathComponent() == directory, target.pathExtension == "snapshot" else { throw unsafe }
        var info = stat()
        if lstat(target.path, &info) != 0, errno == ENOENT {
            throw HvfWindowsSnapshotCommand.failure("the snapshot does not exist", .snapshotGone)
        }
        guard HvfWindowsSnapshotCommand.canonical(directory), HvfWindowsSnapshotCommand.canonical(target),
              HvfWindowsSnapshotCommand.regularDirectory(target) else {
            throw unsafe
        }
        return target
    }

    /// Without a name the snapshot appears under its date.
    static func rename(_ target: URL, to name: String, bundle: URL) throws {
        let file = nameFile(try validatedTarget(target, bundle: bundle))
        try name.trimmingCharacters(in: .whitespacesAndNewlines).write(to: file, atomically: true, encoding: .utf8)
    }

    /// The rename takes the snapshot out of the list whole; removing its files can be interrupted.
    static func delete(_ target: URL, bundle: URL) throws {
        let target = try validatedTarget(target, bundle: bundle), files = FileManager.default
        let deleting = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).deleting")
        try? files.removeItem(at: deleting)
        try files.moveItem(at: target, to: deleting)
        defer { removeLeftovers(bundle: bundle, unfinished: false) }
        try files.removeItem(at: deleting)
    }

    /// What an interrupted delete left: its files, and the name, memory and TPM state of a snapshot that is gone.
    /// `unfinished` also takes a live snapshot that was never finished, whose folder is still empty. Not for a
    /// delete, which can come from the CLI just before the app starts the helper.
    static func removeLeftovers(bundle: URL, unfinished: Bool = true) {
        let directory = directory(bundle: bundle), files = FileManager.default
        guard HvfWindowsSnapshotCommand.canonical(directory) else { return }
        for name in (try? files.contentsOfDirectory(atPath: directory.path)) ?? [] {
            let url = directory.appendingPathComponent(name), snapshot = url.deletingPathExtension()
            let sidecar = ["name", "state", "tpm"].contains(url.pathExtension) && snapshot.pathExtension == "snapshot"
                && HvfWindowsSnapshotCommand.regularFile(url)
                && (!files.fileExists(atPath: snapshot.path) || unfinished && removeReservation(snapshot))
            if sidecar || (name.hasPrefix(".") && name.hasSuffix(".snapshot.deleting")) { try? files.removeItem(at: url) }
        }
    }

    /// A helper that outlived the app can still publish into the empty folder. Ask for it first: rmdir then refuses
    /// a snapshot it has published meanwhile.
    private static func removeReservation(_ snapshot: URL) -> Bool {
        guard (try? FileManager.default.contentsOfDirectory(atPath: snapshot.path))?.isEmpty == true,
              !Shell.isDiskHelperRunning(matching: snapshot.lastPathComponent) else { return false }
        return rmdir(snapshot.path) == 0
    }
}
