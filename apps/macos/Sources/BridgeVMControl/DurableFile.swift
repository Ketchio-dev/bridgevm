import Darwin
import Foundation

/// File steps that must survive a crash or power loss, and bounded reads of saved records.
enum DurableFile {
    /// Refuses links, FIFOs and anything over the limit: records can come from another Mac's library.
    static func read(_ url: URL, maximumBytes: Int = VMLibrary.maximumConfigBytes) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= maximumBytes else { throw CocoaError(.fileReadCorruptFile) }
        return try handle.read(upToCount: maximumBytes) ?? Data()
    }

    static func write(_ data: Data, to destination: URL) throws {
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        try sync(temporary)
        try rename(temporary, to: destination)
    }

    /// Replaces the destination atomically; a link there is replaced, not followed.
    static func rename(_ source: URL, to destination: URL) throws {
        guard Darwin.rename(source.path, destination.path) == 0 else { throw posixError() }
        try sync(destination.deletingLastPathComponent())
    }

    /// Down to the drive itself where the volume supports it.
    static func sync(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else { throw posixError() }
    }

    static func posixError() -> Error { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
