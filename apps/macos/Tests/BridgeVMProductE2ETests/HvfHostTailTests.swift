import XCTest
@testable import BridgeVMProductE2E

/// Host teardown records may follow the report's footer; anything else, or too much, is not the host's.
final class HvfHostTailTests: XCTestCase {
    private let audio = "hda CoreAudio lifecycle: operation=stop osstatus=0 success=true\n" + T17AudioCountersTests.line() + "\n"
        + "hda CoreAudio continuity: active_callbacks=412 gaps=4\n"
    private let renderer = "Sep  1 12:57:02  virgl_render_server[43160] <Debug>: socket disconnected\n"

    private func stops(_ tail: String) -> Bool {
        HvfTerminalReport.stop(in: "BVAGENT READY host=BRIDGEVM t=1\n=== EDK2 boot probe (with Apple hv_gic) ===\n"
            + "\(HvfStopLine.systemOff)\nexits: 1\nserial raw bytes: 15 output bytes: 15\n"
            + "--- serial (tail) ---\nUEFI firmware\r\n\n--- end ---\n\(tail)")?.line == HvfStopLine.systemOff
    }

    func testOnlyBoundedHostRecordsMayFollowTheReport() {
        let timing = "hda stream: runs=1 cbl_ms=10.667\nramfb display timing: ticks=42 late_le_1ms=40\n"
        let short = "hda poll: polls=1\n", long = "hda poll: polls=" + String(repeating: "1", count: 4096) + "\n"
        for (tail, admitted) in [("", true), (audio, true), (timing + audio, true), (String(repeating: short, count: 16), true),
                                 (String(repeating: short, count: 17), false), (long, false), ("guest text\n", false),
                                 (audio + "hda poll: polls=1 \n", false), (audio + "hda poll: polls=1", false)] {
            XCTAssertEqual(HvfHostTail.isBoundedShutdownTail(tail), admitted, tail)
            XCTAssertEqual(stops(tail), admitted, tail)
        }
        XCTAssertTrue(stops(audio + renderer))
        XCTAssertFalse(HvfHostTail.isBoundedShutdownTail(audio + renderer))
    }
}
