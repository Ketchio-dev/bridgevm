import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfPointerCaptureTests: XCTestCase {
    func testReleasingOneButtonKeepsTheOthersCaptured() {
        let capture = HvfPointerCapture()
        var calls: [Int] = []
        capture.arm(button: 0) { calls.append(0) }
        capture.arm(button: 1) { calls.append(1) }
        capture.arm(button: 2) { calls.append(2) }
        capture.disarm(button: 0)
        capture.cancel()
        XCTAssertEqual(calls, [1, 2])
    }
    func testCancellationEmitsLatestReleaseExactlyOnce() {
        let capture = HvfPointerCapture()
        var calls: [Int] = []
        capture.arm { calls.append(1) }
        capture.updateRelease { calls.append(2) }
        capture.cancel(); capture.cancel()
        XCTAssertEqual(calls, [2])
    }

    func testNormalDisarmDoesNotEmitOrRearmOnMove() {
        let capture = HvfPointerCapture()
        var calls = 0
        capture.arm { calls += 1 }
        capture.disarm()
        capture.updateRelease { calls += 1 }
        capture.cancel()
        XCTAssertEqual(calls, 0)
    }

    func testReleaseCanRearmWithoutBeingDiscarded() {
        let capture = HvfPointerCapture()
        var calls: [Int] = []
        capture.arm {
            calls.append(1)
            capture.arm { calls.append(2) }
        }
        capture.cancel(); capture.cancel(); capture.cancel()
        XCTAssertEqual(calls, [1, 2])
    }
}
