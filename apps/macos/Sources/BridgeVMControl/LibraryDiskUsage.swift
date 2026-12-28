import CryptoKit
import Foundation

struct LibraryDiskUsage: Sendable {
    let capacity: UInt64
    let allocated: UInt64
    private struct FileID: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
    }
    private let fileID: FileID

    struct DataDisks: Sendable {
        let count: Int
        let capacity: UInt64?
        let unavailable: [String]

        var summary: String {
            let disks = count == 1 ? "1 data disk" : "\(count) data disks"
            if let capacity { return "\(disks) · \(LibraryDiskUsage.sizeText(capacity)) total capacity" }
            return "\(disks) · \(unavailable.count) unavailable"
        }

        @MainActor var warning: String? {
            guard !unavailable.isEmpty else { return nil }
            let titles = unavailable.map { HvfDataDiskSettings.title($0) }.formatted(.list(type: .and))
            return "\(titles) \(unavailable.count == 1 ? "is" : "are") unavailable. Check Settings › Disk."
        }
    }

    static func readDataDisks(_ config: VMConfig) -> DataDisks? {
        let names = HvfDataDisks.names(config.dataDisks)
        guard !names.isEmpty else { return nil }
        guard config.bundlePath.hasPrefix("/"), !config.bundlePath.utf8.contains(0) else {
            return DataDisks(count: names.count, capacity: nil, unavailable: names)
        }
        // The runtime leases the system disk first, then data disks in registration order.
        // Two names for the same inode cannot both attach, even if both are regular files.
        var claimed = Set<FileID>()
        if let system = read(config) { claimed.insert(system.fileID) }
        var capacity: UInt64 = 0
        var unavailable: [String] = []
        for name in names {
            // The raw NVMe backend needs a writable file with whole 512-byte sectors.
            let path = HvfDataDisks.url(name, bundlePath: config.bundlePath).path
            guard let disk = measure(path), disk.capacity.isMultiple(of: 512), access(path, R_OK | W_OK) == 0,
                  claimed.insert(disk.fileID).inserted, disk.capacity <= UInt64.max - capacity else {
                unavailable.append(name)
                continue
            }
            capacity += disk.capacity
        }
        return DataDisks(count: names.count, capacity: unavailable.isEmpty ? capacity : nil, unavailable: unavailable)
    }

    static func read(_ config: VMConfig) -> Self? {
        let media = HvfMediaLeaseSession.finalMediaPaths(config)
        // Resolve aliases to the bundle's own disk before looking for a restored generation.
        // A link out of the bundle must not select another VM's managed pair.
        guard let disk = canonical(media.disk) else { return nil }
        guard let bundle = canonical(config.bundlePath), disk == bundle + "/disks/hvf-target.raw" else { return measure(disk) }
        return readManaged(disk: disk, vars: canonical(media.vars) ?? media.vars)
    }

    /// Like Rust's fs::canonicalize, which names legacy pairs: URL would drop /private.
    private static func canonical(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The dashboard and Expand Disk must agree on the selected generation.
    static func readManaged(disk: String, vars: String) -> Self? {
        guard let original = measure(disk) else { return nil }

        // After a restore the logical file is a placeholder. Inspect only the bundle's disks
        // directory, never snapshots or the contents of the disk. Don't guess from an orphan.
        let folder = URL(fileURLWithPath: disk).deletingLastPathComponent().path
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        let pairs = names.filter { $0.hasPrefix(".bridgevm-pair-") }
        guard let name = pairs.first else { return original }
        guard pairs.count == 1,
              name == managedPairName
              || name == ".bridgevm-pair-" + pairID(disk, vars) else { return nil }
        let pair = folder + "/" + name
        var info = stat()
        guard lstat(pair, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        if lstat(pair + "/current", &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { return nil }
            return measure(pair + "/current/disk.raw")
        }
        // An interrupted first restore may still explicitly select the original.
        guard errno == ENOENT, lstat(pair + "/original", &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size == 0 else { return nil }
        return original
    }

    static let managedPairName = ".bridgevm-pair-v2-" + pairID("hvf-target.raw", "../metadata/hvf-vars.fd")

    // snapshot_pair/managed.rs: length-prefixed paths, relative for v2 and absolute for legacy pairs.
    private static func pairID(_ disk: String, _ vars: String) -> String {
        var data = Data()
        for path in [disk, vars] {
            withUnsafeBytes(of: UInt64(path.utf8.count).littleEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: path.utf8)
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func measure(_ path: String) -> Self? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_blocks >= 0 else { return nil }
        // Darwin counts allocated blocks in 512-byte units, not the preferred I/O block size.
        return Self(capacity: UInt64(info.st_size), allocated: UInt64(info.st_blocks) * 512,
                    fileID: FileID(device: info.st_dev, inode: info.st_ino))
    }

    static func sizeText(_ bytes: UInt64) -> String {
        if bytes >= 1 << 30 { return HvfDiskGrow.gibText(bytes) }
        if bytes < 1024 { return "\(bytes) B" }
        let (unit, suffix) = bytes >= 1 << 20 ? (1 << 20, "MiB") : (1024, "KiB")
        let size = Double(bytes) / Double(unit)
        return "\(size.formatted(.number.precision(.fractionLength(0...1)))) \(suffix)"
    }
}
