import Darwin
import Foundation

enum HvfWindowsCloneSource {
    enum Phase { case admission, copy }

    static func refusal(for config: VMConfig, phase: Phase) -> String? {
        let bundle = URL(fileURLWithPath: config.bundlePath)
        let disks = bundle.appendingPathComponent("disks")
        let builtin = disks.appendingPathComponent("hvf-target.raw")
        let selected = URL(fileURLWithPath: config.diskPath ?? builtin.path)
        guard selected.resolvingSymlinksInPath().standardizedFileURL == builtin.resolvingSymlinksInPath().standardizedFileURL else {
            return "This VM uses a disk stored outside its folder. Import that disk as a new VM, then duplicate the new VM."
        }
        // Copying keeps a symbolic link, so both VMs would write one file. A missing disk is no obstacle: Windows starts without it.
        for name in HvfDataDisks.names(config.dataDisks) {
            var info = stat()
            if lstat(HvfDataDisks.url(name, bundlePath: config.bundlePath).path, &info) == 0, info.st_mode & S_IFMT != S_IFREG {
                return "This VM’s data disk \(name) isn’t an ordinary file in its folder. Put the file itself there, or remove the disk in Settings, then duplicate the VM."
            }
        }
        if let refusal = HvfWindowsCloneMedia.refusal(bundle: bundle, phase: phase) { return refusal }
        guard hasLocalHistory(bundle) else {
            return "This VM’s snapshots folder isn’t an ordinary folder inside the VM. Restore the folder in metadata/snapshots before duplicating the VM."
        }
        return nil
    }

    // A recursive copy preserves links. Never strip saved sessions through a link
    // back to the original VM. A VM without snapshots has nothing to strip.
    static func hasLocalHistory(_ bundle: URL) -> Bool {
        let directory = HvfWindowsSnapshotStore.directory(bundle: bundle)
        var info = stat()
        if lstat(directory.path, &info) != 0 { return errno == ENOENT }
        return info.st_mode & S_IFMT == S_IFDIR
    }
}

extension LibraryModel {
    func cloneSourceRefusal(for config: VMConfig, action: LibraryFileAction) -> String? {
        guard action == .clone, config.engineKind == .hvfEngine else { return nil }
        return HvfWindowsCloneSource.refusal(for: config, phase: .admission)
    }
}

enum HvfWindowsCloneMedia {
    static func refusal(bundle: URL, phase: HvfWindowsCloneSource.Phase) -> String? {
        // Recursive copying preserves links. Both writable media paths and
        // their internal parents must be ordinary entries before reservation.
        let entries: [(String, mode_t)] = [
            ("", mode_t(S_IFDIR)),
            ("disks", mode_t(S_IFDIR)),
            ("disks/hvf-target.raw", mode_t(S_IFREG)),
            ("metadata", mode_t(S_IFDIR)),
            ("metadata/hvf-vars.fd", mode_t(S_IFREG))
        ]
        for (relative, kind) in entries {
            let url = relative.isEmpty ? bundle : bundle.appendingPathComponent(relative)
            var info = stat()
            if lstat(url.path, &info) == 0 {
                if info.st_mode & mode_t(S_IFMT) == kind { continue }
            } else if errno == ENOENT && phase == .admission {
                // Preserve UI scheduling for absent media; actual copying
                // requires the complete chain before reserving a destination.
                continue
            }
            return "This VM’s disk or boot settings file is missing or stored outside its folder. Restore the files, or import the disk as a new VM and duplicate that VM."
        }
        return nil
    }
}
