#if canImport(AppKit)
import XCTest
@testable import BridgeVMControl

/// A streaming display tick waits briefly for the frame it asked for; an idle one does not wait.
final class HvfFramebufferFreshFrameWaitTests: XCTestCase {
    private var header = [UInt8](repeating: 0, count: 64)

    func testOnlyAStreamingDisplayAsksFirst() {
        var wait = HvfFramebufferFreshFrameWait()
        XCTAssertFalse(wait.streaming, "no frame yet")
        wait.noteTick(presented: true)
        XCTAssertTrue(wait.streaming)
        for _ in 0..<HvfFramebufferFreshFrameWait.idleTicks { wait.noteTick(presented: false) }
        XCTAssertTrue(wait.streaming, "a 64 Hz guest on a faster screen skips ticks")
        wait.noteTick(presented: false)
        XCTAssertFalse(wait.streaming, "idle: ask at the end of the tick again")
        wait.noteTick(presented: true)
        wait.reset()
        XCTAssertFalse(wait.streaming, "a new mapping starts idle")
    }

    func testTheWaitEndsWhenTheWriterPublishes() {
        var wait = HvfFramebufferFreshFrameWait()
        var loads = 0
        wait.clock = { 0 }
        wait.pause = {}
        // Shown 10; the writer is mid-frame (11) on the third look and done (12) on the fifth.
        wait.loadSequence = { _ in
            loads += 1
            return loads < 3 ? 10 : (loads < 5 ? 11 : 12)
        }
        header.withUnsafeBytes { XCTAssertTrue(wait.waitForNewFrame($0.baseAddress!, shown: 10)) }
        XCTAssertEqual(loads, 5, "an odd sequence is a frame still being written")
    }

    func testTheWaitGivesUpAfterItsBudget() {
        var wait = HvfFramebufferFreshFrameWait()
        var now: UInt64 = 0
        wait.clock = { now += 400_000; return now }
        wait.pause = {}
        wait.loadSequence = { _ in 10 }
        header.withUnsafeBytes { XCTAssertFalse(wait.waitForNewFrame($0.baseAddress!, shown: 10)) }
        XCTAssertTrue(now <= 400_000 + HvfFramebufferFreshFrameWait.budgetNanoseconds + 400_000, "stopped at the budget")
    }
}
#endif
