import CryptoKit
import Foundation

enum FileSHA256 {
    static func hex(_ path: String) -> String? {
        var hasher = SHA256()
        guard (try? hash(path, into: &hasher)) != nil else { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The path can be the user's choice: never follow a link or wait on a FIFO.
    private static func hash(_ path: String, into hasher: inout SHA256) throws {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw DurableFile.posixError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadUnknown)
        }
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 8 << 20) }), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
    }
}
