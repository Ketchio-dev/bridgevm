import Darwin
import Foundation

/// Only saved registrations in this library are inspected, without recovery.
/// This is a refusal check, not a cross-library or concurrent-writer lock.
enum HvfPendingDeletionReferences {
    static func validate(_ selected: VMConfig, rootURL: URL) throws {
        try LibrarySavedReferences.validate(selected, rootURL: rootURL,
            affectedPath: rootURL.appendingPathComponent(selected.slug))
    }

    /// Also accepts an already-retained request; no saved registrations are loaded here.
    static func references(config: VMConfig, request: HvfWindowsInstallRequest? = nil,
                           removedEntry: URL) -> Bool {
        let paths = [config.bundlePath, config.diskPath, config.isoPath, config.launchSpecPath,
                     config.runnerPath, config.handoffPath, config.sshKeyPath, config.leasesPath,
                     request?.isoPath, request?.driverPackageDir, request?.guestPayloadDirectory,
                     request?.guestPayloadManifest, request?.unattendedPath]
        for path in paths.compactMap({ $0 }) where !path.isEmpty {
            if LibraryDeletionPathReference.mayReference(path, removedEntry: removedEntry) { return true }
        }
        return false
    }

}

enum LibraryDeletionPathReference {
    static func mayReference(_ path: String, removedEntry: URL) -> Bool {
        let entry = removedEntry.resolvingSymlinksInPath().standardizedFileURL.path
        let url = URL(fileURLWithPath: path)
        // Keep both: deleting an in-entry symlink destroys its saved path even
        // when its target is external; an external alias can resolve inside.
        for candidate in [url.standardizedFileURL.path, url.resolvingSymlinksInPath().standardizedFileURL.path] {
            if candidate == entry || candidate.hasPrefix(entry + "/") { return true }
        }
        var selected = stat()
        guard stat(removedEntry.path, &selected) == 0 else { return true }
        // Case and Unicode aliases depend on the filesystem. Walking the saved
        // path's parents also catches an aliased in-entry link to external data.
        var ancestor = url.path
        while true {
            var current = stat()
            if stat(ancestor, &current) == 0 {
                if current.st_dev == selected.st_dev && current.st_ino == selected.st_ino { return true }
            } else if errno != ENOENT {
                return true // An unreadable or cyclic path cannot establish independence.
            }
            let parent = (ancestor as NSString).deletingLastPathComponent
            if parent == ancestor { return ancestor != "/" }
            ancestor = parent
        }
    }
}
