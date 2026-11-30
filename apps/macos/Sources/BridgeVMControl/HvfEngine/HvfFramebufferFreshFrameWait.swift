#if canImport(AppKit)
import Darwin

/// While Windows keeps drawing, a display tick asks the writer for a frame first and waits briefly for it, so
/// the frame Windows just drew shows on this tick instead of the next one. Without it a frame reaches the
/// window a whole display period after the writer copied it: the tick asked at its end, the writer copied at
/// once, and only the next tick took the copy (17-33 ms old at its vsync on a 75 Hz screen).
///
/// The writer answers a request within about a millisecond (ramfb_display_request_tests.rs). The wait looks
/// at the header's sequence word every `sliceMicroseconds`: a short sleep wakes within ~0.1 ms of its time
/// (usleep(100): p50 171 µs, p99 208 µs on the development Mac), unlike a periodic timer
/// (display-export-20261023), and costs far less than spinning (measured: spinning took the app from ~49 to
/// ~200 mW during a full-screen animation). An idle display does not wait: after `idleTicks` ticks without
/// a new frame the tick asks at its end again, as before.
struct HvfFramebufferFreshFrameWait {
    /// The longest a tick waits for the frame it asked for.
    static let budgetNanoseconds: UInt64 = 1_500_000
    /// Ticks without a new frame after which the display counts as idle.
    static let idleTicks = 2
    static let sliceMicroseconds: useconds_t = 100

    var clock: () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    var loadSequence: (UnsafeRawPointer) -> UInt64 = HvfFramebufferFrameReader.acquireSequence
    var pause: () -> Void = { usleep(HvfFramebufferFreshFrameWait.sliceMicroseconds) }
    private(set) var ticksSinceFrame = Int.max

    /// Frames arrived on one of the last `idleTicks` ticks.
    var streaming: Bool { ticksSinceFrame <= Self.idleTicks }

    mutating func noteTick(presented: Bool) {
        ticksSinceFrame = presented ? 0 : (ticksSinceFrame == .max ? .max : ticksSinceFrame + 1)
    }

    /// Forget the stream, e.g. after the mapping was replaced.
    mutating func reset() { ticksSinceFrame = .max }

    /// Waits until the writer has published a frame other than `shown`, or the budget has passed; true when one came.
    func waitForNewFrame(_ pointer: UnsafeRawPointer, shown: UInt64) -> Bool {
        let start = clock()
        while true {
            let sequence = loadSequence(pointer)
            if sequence & 1 == 0, sequence != shown { return true }
            if clock() &- start >= Self.budgetNanoseconds { return false }
            pause()
        }
    }
}
#endif
