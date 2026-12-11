import Foundation

public final class TailOffsetReader {
    private var cursor: HvfTailFileCursor
    private var accumulator = HvfTailLineAccumulator()
    public private(set) var bytesReadLastCall = 0
    /// Where the next read starts: the end of what has been read.
    public var offset: UInt64 { cursor.offset }
    public init(startingAt offset: UInt64 = 0) { cursor = HvfTailFileCursor(startingAt: offset) }

    /// Capture the boundary before sending a command or replaying an existing run.
    public static func size(of url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value
    }

    public func readNewLines(from url: URL) -> [String] {
        bytesReadLastCall = 0
        guard let handle = HvfTailFileCursor.openFile(url) else { return [] }
        defer { try? handle.close() }
        guard let state = cursor.admit(handle, path: url.standardizedFileURL.path) else { return [] }
        if state.reset { accumulator.reset() }
        guard state.size != cursor.offset else { return [] }
        do {
            try handle.seek(toOffset: cursor.offset)
            let data = try handle.read(upToCount: 1_048_576) ?? Data()
            cursor.advance(data.count)
            bytesReadLastCall = data.count
            return accumulator.consume(data)
        } catch {
            return []
        }
    }
}
