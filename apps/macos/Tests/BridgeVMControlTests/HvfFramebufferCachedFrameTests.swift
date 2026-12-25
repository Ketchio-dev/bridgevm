import AppKit
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfFramebufferCachedFrameTests: XCTestCase {
    private typealias Frame = HvfFramebufferAvailabilityFixture

    func testIdleAndOddSequenceKeepValidCachedFrameAndComposition() throws {
        try Frame.run { fixture, session, view, path in
            let contents = try Frame.contents(view), target = session.textInputTarget
            Frame.mark(view)
            view.refreshFrame(at: 1)
            try Frame.update(UInt64(3), offset: 24, path: path)
            view.refreshFrame(at: 2)
            XCTAssertTrue(try Frame.contents(view) === contents)
            XCTAssertTrue(view.guestInputAvailable)
            XCTAssertTrue(view.hasMarkedText())
            XCTAssertEqual(session.textInputTarget, target)
            XCTAssertEqual(try fixture.commands().count, 1)
        }
    }

    func testReplacementWithSameSequenceRequiresNewValidatedFrame() throws {
        try Frame.run { _, session, view, path in
            let target = session.textInputTarget
            let replacement = path.appendingPathExtension("new")
            try Frame.writeFrame(replacement, pixel: 0xffaabbcc)
            XCTAssertEqual(Darwin.rename(replacement.path, path.path), 0)
            view.refreshFrame(at: 1)
            XCTAssertFalse(view.guestInputAvailable)
            XCTAssertNil(view.layer?.contents)
            XCTAssertNotEqual(session.textInputTarget, target)
            view.refreshFrame(at: 2)
            XCTAssertTrue(view.guestInputAvailable)
            XCTAssertEqual(try Frame.pixels(view), Data([0xcc, 0xbb, 0xaa, 0xff]))
        }
    }
}
