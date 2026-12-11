import Foundation

/// Calls `onChange` on the main queue soon after run.log grows, instead of at the session's next 100 ms poll.
/// App Windows uses it: each guest window move is a WINCHANGED line, then a window list, and waiting up to
/// 100 ms for each of them made the Mac windows trail the guest's by about 170 ms.
@MainActor
public final class HvfRunLogWatch {
    private let source: DispatchSourceFileSystemObject

    /// nil when run.log cannot be opened; the session's timer still reads it.
    public init?(path: String, onChange: @escaping @MainActor () -> Void) {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.extend, .write], queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { onChange() } }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    public func cancel() { source.cancel() }

    deinit { source.cancel() }
}
