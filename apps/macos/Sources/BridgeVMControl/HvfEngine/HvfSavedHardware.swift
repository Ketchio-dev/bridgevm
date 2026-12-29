import Darwin
import Foundation

/// A hint for restoring a live snapshot, not a check of the saved VM or permission to resume it.
struct HvfSavedHardware: Equatable, Sendable {
    let cpus: Int
    let memoryMiB: Int

    init?(shape: Substring) {
        let fields = shape.split(separator: " ", maxSplits: 2)
        guard fields.count >= 2, fields[0].hasPrefix("cpus="), fields[1].hasPrefix("ram="),
              let count = Int(fields[0].dropFirst(5)), HvfEngineConfig.supportedCPURange.contains(count),
              let bytes = Int(fields[1].dropFirst(4)), bytes.isMultiple(of: 1 << 20),
              (1024...65_536).contains(bytes >> 20) else { return nil }
        cpus = count
        memoryMiB = bytes >> 20
    }

    /// The length-prefixed machine shape follows RAM. Packed saves put its offset in the header.
    /// Read just the header and the start of the shape. Never load guest RAM or device state.
    static func read(_ url: URL) -> Self? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        func read(_ length: Int, at offset: Int64) -> Data? {
            var data = Data(count: length)
            return data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, length, offset) } == length ? data : nil
        }
        func word(_ data: Data, _ at: Int = 0) -> Int64 {
            data.withUnsafeBytes { Int64(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: Int64.self)) }
        }
        guard let header = read(32, at: 0) else { return nil }
        let ram = word(header, 8), state = word(header, 16)
        guard ((1 << 30)...(64 << 30)).contains(ram), (9...(1 << 30)).contains(state) else { return nil }
        let offset: Int64
        if header.starts(with: "BVMSUSP1".utf8) { offset = 16_384 + ram }
        else if header.starts(with: "BVMSUSP2".utf8) { offset = word(header, 24) }
        else { return nil }
        guard (16_384...(16_384 + ram)).contains(offset), info.st_size == offset + state,
              let size = read(8, at: offset), (1...(state - 8)).contains(word(size)),
              let prefix = read(Int(min(word(size), 64)), at: offset + 8),
              let shape = String(data: prefix, encoding: .utf8), let saved = Self(shape: shape[...]),
              Int64(saved.memoryMiB) << 20 == ram else { return nil }
        return saved
    }

    var description: String {
        let memory = memoryMiB.isMultiple(of: 1024) ? VMResourceLimits.memoryText(mib: memoryMiB) : "\(memoryMiB) MiB"
        return "\(VMResourceLimits.cpuText(cpus)) and \(memory) of memory"
    }

    func differs(from current: HvfEngineConfig) -> Bool {
        cpus != current.smpCpus || memoryMiB != current.ramMiB
    }
}
