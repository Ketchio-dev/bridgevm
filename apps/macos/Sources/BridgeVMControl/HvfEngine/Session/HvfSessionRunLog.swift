import Foundation
import BridgeVMRuntimeIO

/// One observation of a run, including guest reboots. Always replace the file cursor,
/// any open command frame and the attachment boundary together when observing a new run.
final class HvfSessionRunLog {
    private let reader = TailOffsetReader()
    private var stream = BvAgentEvent.Stream()
    private var backlogEnd: UInt64?
    private var resumePending = false
    private var serviceBoot: Int?

    func beginBacklog(at url: URL) {
        backlogEnd = TailOffsetReader.size(of: url)
        resumePending = true
    }

    /// The batch ending exactly at the boundary is historical *during* event dispatch.
    /// Once dispatched, that same batch completes replay and can release the pending resume.
    var readingBacklog: Bool { backlogEnd.map { reader.offset <= $0 } ?? false }
    var offset: UInt64 { reader.offset }
    var caughtUp: Bool { offset >= (backlogEnd ?? 0) }

    /// Several generations can share a run.log. Remember only the last service start
    /// until the whole attachment snapshot has been observed, even across many polls.
    func deferService(boot: Int) -> Bool {
        guard resumePending else { return false }
        serviceBoot = boot
        return true
    }

    func takeService(boot: Int) -> Bool {
        guard caughtUp, let serviceBoot else { return false }
        self.serviceBoot = nil
        return serviceBoot == boot
    }

    func takeResume() -> Bool {
        guard resumePending, caughtUp else { return false }
        resumePending = false
        return true
    }

    func readLines(from url: URL) -> [String] { reader.readNewLines(from: url) }
    func events(in lines: [String]) -> [BvAgentEvent] { stream.parse(lines) }

    /// The terminal receipt can precede the last log poll. Keep the same command parser so
    /// guest output cannot become a storage diagnostic. Bound the drain even if something
    /// else is still appending to the file (64 one-MiB reads).
    func drain(from url: URL, consume: (BvAgentEvent) -> Void) {
        for _ in 0..<64 {
            for event in events(in: readLines(from: url)) { consume(event) }
            if reader.bytesReadLastCall == 0 { break }
        }
    }
}
