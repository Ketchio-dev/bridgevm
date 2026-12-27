import CryptoKit
import Foundation

struct LibraryDiskUsage: Sendable {
    let capacity: UInt64
    let allocated: UInt64

    static func read(_ config: VMConfig) -> Self? {
        let media = HvfMediaLeaseSession.finalMediaPaths(config)
        guard media.disk.hasPrefix("/"), !media.disk.utf8.contains(0), let original = measure(media.disk) else { return nil }
        guard media.disk == config.bundlePath + "/disks/hvf-target.raw" else { return original }

        // After a restore the logical file is a placeholder. Inspect only the bundle's disks
        // directory, never snapshots or the contents of the disk. Don't guess from an orphan.
        let folder = config.bundlePath + "/disks"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        let pairs = names.filter { $0.hasPrefix(".bridgevm-pair-") }
        guard let name = pairs.first else { return original }
        guard pairs.count == 1,
              name == ".bridgevm-pair-v2-" + pairID("hvf-target.raw", "../metadata/hvf-vars.fd")
              || name == ".bridgevm-pair-" + pairID(media.disk, media.vars) else { return nil }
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
        return Self(capacity: UInt64(info.st_size), allocated: UInt64(info.st_blocks) * 512)
    }

    static func sizeText(_ bytes: UInt64) -> String {
        if bytes >= 1 << 30 { return HvfDiskGrow.gibText(bytes) }
        if bytes < 1024 { return "\(bytes) B" }
        let (unit, suffix) = bytes >= 1 << 20 ? (1 << 20, "MiB") : (1024, "KiB")
        let size = Double(bytes) / Double(unit)
        return "\(size.formatted(.number.precision(.fractionLength(0...1)))) \(suffix)"
    }
}
