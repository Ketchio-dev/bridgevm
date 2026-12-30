import Darwin
import Foundation

/// File transport only. The session validates commands and admits them for this boot before calling.
public enum HvfControlFileAppend {
    public static func appendLine(_ line: String, to path: String) throws {
        try append(Data((line + "\n").utf8), to: URL(fileURLWithPath: path, isDirectory: false))
    }

    typealias Write = (Int32, UnsafeRawPointer?, Int) -> Int

    /// One checked write, without retrying a partial command. The dependency is the final write only.
    static func append(_ data: Data, to url: URL, write: Write = Darwin.write) throws {
        // Create and append in one open. Two first writers must never truncate
        // each other's commands. Prepare the directory only if it is missing.
        let flags = O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC
        var descriptor = Darwin.open(url.path, flags, 0o600)
        if descriptor < 0, errno == ENOENT {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            descriptor = Darwin.open(url.path, flags, 0o600)
        }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(descriptor) }
        let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        guard written == data.count else {
            throw NSError(domain: "BridgeVM.ControlFileAppend", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "control command write was incomplete"])
        }
    }
}
