import AppKit
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfSaveScreenshotTests: XCTestCase {
    func testPNGKeepsTheDisplayedFrameEvenWhenTheSurfaceIsReusedBeforeSaving() throws {
        try HvfFramebufferAvailabilityFixture.run { fixture, session, view, path in
            let frame = HvfFramebufferDamageFrame([0xff0000, 0, 0, 0, 0, 0, 0, 0x0000ff], sequence: 4)
            try frame.write(path.path)
            view.refreshFrame(at: 1)
            XCTAssertTrue(HvfVirtualMachineMenuState(session: session).savesScreen)
            let frozen = try XCTUnwrap(session.frameSource.screenshot())
            for seq: UInt64 in [6, 8, 10] {
                try frame.changing([0: 0x00ff00, 7: 0], sequence: seq).write(path.path)
                view.refreshFrame(at: Double(seq))
            }
            XCTAssertEqual(session.frameSource.lastProcessedSeq, 10)
            let url = fixture.evidence.appendingPathComponent("screen.png")
            try HvfScreenshot.save(frozen, to: url)
            let data = try Data(contentsOf: url)
            XCTAssertTrue(data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
            let pixels = try XCTUnwrap(NSBitmapImageRep(data: data))
            XCTAssertEqual(pixels.pixelsWide, 4)
            XCTAssertEqual(pixels.pixelsHigh, 2)
            XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: 0, y: 0)).redComponent, 1, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: 3, y: 1)).blueComponent, 1, accuracy: 0.01)
            XCTAssertNil(session.secondDisplay.frameSource.screenshot())
            session.connectionState = .stopped
            XCTAssertFalse(HvfVirtualMachineMenuState(session: session).savesScreen)
        }
    }
}
