import Foundation

/// A Parallels disk is a folder: `Windows.pvm` holds `harddisk.hdd`, which holds
/// `DiskDescriptor.xml` and the files with the data. Finder shows each as one file only
/// on a Mac with Parallels Desktop, so a user can pick any of the three levels.
enum HvfParallelsDisk {
    static let severalDisks = "This Parallels VM has more than one disk. Choose the .hdd disk with Windows inside the VM’s folder."

    /// The `.hdd` folder that `path` names: itself, a file in it, or the only disk of a `.pvm`.
    static func folder(at path: String) -> URL? {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        if isDisk(url) { return url }
        if ["hds", "hdd", "xml"].contains(url.pathExtension.lowercased()) {
            let parent = url.deletingLastPathComponent()
            return isDisk(parent) ? parent : nil
        }
        let disks = disks(inVM: url)
        return disks.count == 1 ? disks[0] : nil
    }

    /// Whether `path` is a Parallels disk or VM, including a VM the import form asks about.
    static func isNamed(by path: String) -> Bool { folder(at: path) != nil || hasSeveralDisks(path) }

    static func hasSeveralDisks(_ path: String) -> Bool {
        disks(inVM: URL(fileURLWithPath: path).resolvingSymlinksInPath()).count > 1
    }

    /// The files another app holds open while its VM runs, and that a copy reads.
    static func files(in folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }

    private static func disks(inVM url: URL) -> [URL] {
        guard url.pathExtension.lowercased() == "pvm" else { return [] }
        return files(in: url).filter { $0.pathExtension.lowercased() == "hdd" && isDisk($0) }
    }

    private static func isDisk(_ url: URL) -> Bool {
        VMLibrary.isReadableRegularFile(url.appendingPathComponent("DiskDescriptor.xml").path)
    }
}
