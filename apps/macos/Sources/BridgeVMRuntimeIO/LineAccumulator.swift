import Foundation

/// The installer pipe can deliver chunks concurrently. Keep its framing state behind one lock.
public final class LineAccumulator: @unchecked Sendable {
    static let maximumLineBytes = HvfTailLineAccumulator.maximumLineBytes
    private var lines = HvfTailLineAccumulator()
    private let lock = NSLock()

    public init() {}

    public func append(_ data: Data) -> [String] {
        lock.withLock { lines.consume(data, from: .installerPipe) }
    }

    var pendingByteCount: Int { lock.withLock { lines.pending.count } }
}
