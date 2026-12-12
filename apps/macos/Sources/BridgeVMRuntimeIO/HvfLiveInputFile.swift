import Darwin
import Foundation

/// One legacy channel identity until an explicit session lifecycle reset.
/// The consumer may compact this inode, but a replacement is not the same channel.
public final class HvfLiveInputFile {
    private var handle: FileHandle?
    private var path: URL?
    private var identity: stat?

    public init() {}

    /// Owned launches prepare this file before the first key or control request. Keep its
    /// identity even if an ancestor is replaced before the first write.
    public func pin(in evidenceDirectory: String) {
        let url = URL(fileURLWithPath: evidenceDirectory).appendingPathComponent("input.ctl")
        guard path == nil else { return }
        // A failed pin cannot silently turn into a first write to a different file.
        path = url
        try? open(url)
    }

    public func appendLine(_ line: String, in evidenceDirectory: String,
                           admit: (() throws -> Void)? = nil) throws {
        let url = URL(fileURLWithPath: evidenceDirectory).appendingPathComponent("input.ctl")
        try append(Data((line + "\n").utf8), to: url, admit: admit)
    }

    func append(_ data: Data, to url: URL, admit: (() throws -> Void)? = nil) throws {
        guard path == nil || path == url else { throw failure() }
        if handle == nil, path == nil { try open(url) }
        guard let handle, let identity else { throw failure() }
        let descriptor = handle.fileDescriptor
        // A CLI request has a deadline. Never block the app waiting for a busy control file.
        guard flock(descriptor, admit == nil ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else { throw failure() }
        defer { flock(descriptor, LOCK_UN) }
        var opened = stat(), named = stat()
        guard fstat(descriptor, &opened) == 0, lstat(url.path, &named) == 0,
              Self.regularOwned(opened), Self.regularOwned(named),
              Self.same(identity, opened), Self.same(identity, named) else { throw failure() }
        try admit?()
        // A cached offset is stale after the consumer truncates this same inode.
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    private func open(_ url: URL) throws {
        let flags = O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var descriptor = Darwin.open(url.path, flags)
        if descriptor < 0, errno == ENOENT {
            descriptor = Darwin.open(url.path, flags | O_CREAT | O_EXCL, 0o600)
        }
        guard descriptor >= 0 else { throw failure() }
        var opened = stat(), named = stat()
        guard fstat(descriptor, &opened) == 0, lstat(url.path, &named) == 0,
              Self.regularOwned(opened), Self.regularOwned(named), Self.same(opened, named) else {
            Darwin.close(descriptor)
            throw failure()
        }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        identity = opened
        path = url
    }

    public func close() {
        try? handle?.close()
        handle = nil
        identity = nil
        path = nil
    }

    private static func same(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
    }

    private static func regularOwned(_ value: stat) -> Bool {
        value.st_mode & S_IFMT == S_IFREG && value.st_uid == geteuid() && value.st_nlink == 1
    }

    private func failure() -> NSError {
        NSError(domain: "BridgeVM.LiveInputFile", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "input channel is unavailable, unsafe or replaced"])
    }

    deinit { close() }
}
