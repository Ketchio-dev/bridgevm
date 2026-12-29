import Darwin
import Foundation

enum HvfCameraSocket {
    /// Only the VMM for this boot may receive frames. A matching socket
    /// name is insufficient, so check the connected process itself.
    static func open(helper: pid_t) -> Int32? {
        guard helper > 0 else { return nil }
        var address = sockaddr_un()
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(size)
        let path = "/private/tmp/bridgevm-camera-\(getpid())-\(helper).sock"
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var timeout = timeval(tv_sec: 0, tv_usec: 180_000)
        var on: Int32 = 1, room: Int32 = 1 << 20
        let intSize = socklen_t(MemoryLayout<Int32>.size)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // A full accept queue must never block the menu action.
        let flags = fcntl(fd, F_GETFL)
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &room, intSize)
        var pid: pid_t = -1
        var length = intSize
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, intSize) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              withUnsafePointer(to: &address, {
                  $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
              }) == 0,
              fcntl(fd, F_SETFL, flags) == 0,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid == helper else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    static func send(_ frame: Data, to fd: Int32) -> Bool {
        guard frame.count == HvfCameraPixels.bytes else { return false }
        return frame.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.send(fd, bytes.baseAddress! + offset, bytes.count - offset, 0)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }
}
