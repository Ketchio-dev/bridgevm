import Darwin
import Foundation

/// The app that owns a library. Each library has a private folder in /tmp: whoever holds its lock is the owner,
/// and `bridgevm app` reaches it through the socket there.
final class NativeRuntimeOwner: @unchecked Sendable {
    /// The answer to a call, unless `expires` has passed: the CLI has given up by then.
    typealias Handler = @Sendable (NativeRuntimeCall, _ expires: TimeInterval) async throws -> any Encodable
    let library: NativeRuntimeLibraryHandle
    private let folder: NativeRuntimeSocketFolder
    private let mutex = NSLock()
    private var listener: DispatchSourceRead?
    private var closed = false

    init(library: NativeRuntimeLibraryHandle) throws {
        folder = try NativeRuntimeSocketFolder(library: library.identity, create: true)
        try library.validateCurrentIdentity()
        // The lock is on the folder itself. macOS deletes files in /tmp untouched for over three days, a held
        // lock file included, but not a folder with the owner's socket in it.
        guard flock(folder.descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? NativeRuntimeError.ownerBusy : .invalidEndpoint
        }
        self.library = library
    }

    func start(handler: @escaping Handler) throws {
        // A crashed owner leaves its socket behind.
        unlink(folder.socketPath)
        let fd = try NativeRuntimeSocket.make()
        guard folder.withAddress({ Darwin.bind(fd, $0, $1) }) == 0, listen(fd, 16) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { Darwin.close(fd); throw NativeRuntimeError.invalidEndpoint }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            let peer = accept(fd, nil, nil)
            guard peer >= 0 else { return }
            DispatchQueue.global(qos: .userInitiated).async { Self.serve(peer, handler) }
        }
        source.setCancelHandler { Darwin.close(fd) }
        mutex.withLock { listener = source }
        source.resume()
    }

    /// A call that fails gets no answer.
    private static func serve(_ fd: Int32, _ handler: @escaping Handler) {
        let expires = ProcessInfo.processInfo.systemUptime + NativeRuntimeSocket.timeout
        guard let bytes = try? NativeRuntimeSocket.configure(fd).readAll(limit: 8_192),
              let call = try? JSONDecoder().decode(NativeRuntimeCall.self, from: bytes),
              !["", ".", ".."].contains(call.vmID), !call.vmID.contains("/") else { Darwin.close(fd); return }
        Task {
            defer { Darwin.close(fd) }
            try? NativeRuntimeSocket(fd).write(NativeRuntimeSocket.encode(try await handler(call, expires)))
        }
    }

    /// The lock is held for the whole session, so a request only rechecks that the owner is open and the
    /// library folder is still the one it owns (it may have been moved or replaced).
    func validateCurrentOwnership() throws {
        guard !mutex.withLock({ closed }) else { throw NativeRuntimeError.ownerUnavailable }
        try library.validateCurrentIdentity()
    }

    func close() {
        mutex.withLock {
            guard !closed else { return }
            closed = true
            if let listener { listener.cancel(); unlink(folder.socketPath) }
            _ = flock(folder.descriptor, LOCK_UN)
        }
    }

    deinit { close() }
}

enum NativeRuntimeClient {
    static func query<Reply: Decodable>(library: NativeRuntimeLibraryHandle, _ call: NativeRuntimeCall,
                                        as reply: Reply.Type = Reply.self) throws -> Reply {
        let folder = try NativeRuntimeSocketFolder(library: library.identity, create: false)
        let fd = try NativeRuntimeSocket.make()
        defer { Darwin.close(fd) }
        let socket = try NativeRuntimeSocket.configure(fd, connecting: folder)
        try socket.write(NativeRuntimeSocket.encode(call))
        shutdown(fd, SHUT_WR)
        let answer = try socket.readAll(limit: 1 << 20)
        guard !answer.isEmpty else { throw NativeRuntimeError.transportFailure }
        do { return try JSONDecoder().decode(Reply.self, from: answer) } catch { throw NativeRuntimeError.invalidMessage }
    }
}

/// `/private/tmp/bridgevm-app-UID/LIBRARY`. Anyone can write to /tmp, so both folders must be this user's own.
final class NativeRuntimeSocketFolder: Sendable {
    let path: String
    let descriptor: Int32
    var socketPath: String { path + "/status.sock" }

    init(library: NativeRuntimeLibraryIdentity, create: Bool) throws {
        let parent = "/private/tmp/bridgevm-app-\(geteuid())"
        path = parent + "/" + library.namespaceDigest.prefix(32)
        Darwin.close(try Self.open(parent, create: create))
        descriptor = try Self.open(path, create: create)
    }

    private static func open(_ path: String, create: Bool) throws -> Int32 {
        if create, mkdir(path, 0o700) != 0, errno != EEXIST { throw NativeRuntimeError.invalidEndpoint }
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT ? NativeRuntimeError.ownerUnavailable : .invalidEndpoint }
        var value = stat()
        guard fstat(fd, &value) == 0, value.st_uid == geteuid(), value.st_mode & 0o777 == 0o700 else {
            Darwin.close(fd); throw NativeRuntimeError.invalidEndpoint
        }
        return fd
    }

    func withAddress(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX); address.sun_len = UInt8(size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(socketPath.utf8)) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, size) }
        }
    }

    deinit { Darwin.close(descriptor) }
}

/// One end of a connection. A read or a write that waits longer than `timeout` fails.
struct NativeRuntimeSocket {
    static let timeout: TimeInterval = 2
    private let descriptor: Int32
    init(_ descriptor: Int32) { self.descriptor = descriptor }

    static func make() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw NativeRuntimeError.transportFailure }
        return fd
    }

    /// Ready to use with this user's own process at the other end.
    static func configure(_ fd: Int32, connecting folder: NativeRuntimeSocketFolder? = nil) throws -> Self {
        var limit = timeval(tv_sec: Int(timeout), tv_usec: 0), on: Int32 = 1
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC); _ = fcntl(fd, F_SETFL, 0)
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(fd, SOL_SOCKET, option, &limit, socklen_t(MemoryLayout<timeval>.size))
        }
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        if let folder, folder.withAddress({ Darwin.connect(fd, $0, $1) }) != 0 { throw NativeRuntimeError.ownerUnavailable }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw NativeRuntimeError.peerRejected }
        return Self(fd)
    }

    static func encode(_ value: any Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    /// Until the other end has written everything.
    func readAll(limit: Int) throws -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8_192)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { return data }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw errno == EAGAIN ? NativeRuntimeError.timedOut : .transportFailure }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= limit else { throw NativeRuntimeError.invalidMessage }
        }
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress! + sent, bytes.count - sent)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw errno == EAGAIN ? NativeRuntimeError.timedOut : .transportFailure }
                sent += count
            }
        }
    }
}
