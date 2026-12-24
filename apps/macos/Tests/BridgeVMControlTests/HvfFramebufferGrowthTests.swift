import AppKit
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfFramebufferGrowthTests: XCTestCase {
    private typealias Frame = HvfFramebufferAvailabilityFixture

    func testRequestedLargerFrameReachesBothViewsWithoutLosingInput() throws {
        try Frame.run { _, session, view, path in
            let source = view.frameSource, target = session.textInputTarget
            let other = FBLayerView(session: session, crop: CGRect(x: 0, y: 0, width: 1, height: 1))
            defer { other.teardown() }
            let original = try XCTUnwrap(source.framebufferMapping)
            try Frame.update(HvfFramebufferFrameRequester.marker, offset: 40, path: path)
            source.frameRequester.clock = { 42 }
            // Answer the actual request after the tick has checked its mapping, before it reads the frame.
            source.freshFrameWait.loadSequence = { pointer in
                do {
                    let deadline = ContinuousClock.now + .seconds(2)
                    let request = withUnsafeBytes(of: UInt64(42).littleEndian) { Data($0) }
                    while try Data(contentsOf: path)[32..<40] != request {
                        guard ContinuousClock.now < deadline else {
                            XCTFail("The writer did not receive the request")
                            return 0
                        }
                        usleep(1000)
                    }
                    try Self.grow(path, height: 2)
                } catch { XCTFail("Failed to answer the frame request: \(error)") }
                return HvfFramebufferFrameReader.acquireSequence(pointer)
            }
            XCTAssertEqual(view.refreshFrame(at: 1), .presented(sequence: 4, previous: .max, published: 0))
            XCTAssertEqual(original.currentLength(matching: path.path), 72)
            XCTAssertEqual(source.framebufferMapping?.length, 72)
            XCTAssertEqual(session.textInputTarget, target, "No display loss, even temporarily")
            XCTAssertTrue(view.guestInputAvailable && other.guestInputAvailable)
            guard view.guestInputAvailable else { return }
            XCTAssertTrue(try Frame.contents(view) === Frame.contents(other))
            XCTAssertEqual(try Frame.pixels(view), Data([0x33, 0x22, 0x11, 0xff, 0xcc, 0xbb, 0xaa, 0xff]))
        }
    }

    func testStableGeometryStillTooLargeAfterGrowthInvalidatesDisplay() throws {
        try Frame.run { _, session, view, path in
            let target = session.textInputTarget
            let tick = refresh(view) { read in
                // Only two rows of bytes for a stable three-row header.
                if read == 1 { try Self.grow(path, height: 3) }
            }
            XCTAssertEqual(tick, .unmapped)
            XCTAssertNil(view.layer?.contents)
            XCTAssertFalse(view.guestInputAvailable)
            XCTAssertNotEqual(session.textInputTarget, target)
        }
    }

    func testSecondGrowthDoesNotStartAnotherRemapInTheSameTick() throws {
        try Frame.run { _, _, view, path in
            let tick = refresh(view) { read in
                if read == 1 { try Self.grow(path, height: 2) }
                if read == 2 { try Self.grow(path, height: 3, sequence: 6, offset: 72) }
            }
            XCTAssertEqual(tick, .unmapped, "Don't keep remapping or copy beyond the second mapping")
            XCTAssertEqual(view.refreshFrame(at: 2), .presented(sequence: 6, previous: .max, published: 0))
        }
    }

    func testLargerReplacementIsNotAnInPlaceResize() throws {
        try Frame.run { _, session, view, path in
            let target = session.textInputTarget
            let replacement = path.appendingPathExtension("new")
            try Frame.writeFrame(replacement)
            try Self.grow(replacement, height: 2)
            let tick = refresh(view) { read in
                guard read == 1 else { return }
                try Self.grow(path, height: 2)
                XCTAssertEqual(Darwin.rename(replacement.path, path.path), 0)
            }
            XCTAssertEqual(tick, .unmapped)
            XCTAssertNotEqual(session.textInputTarget, target)
            XCTAssertNil(view.layer?.contents)
        }
    }

    func testTornGeometryRetriesUnderTheSeqlockWithoutRemapping() throws {
        try Frame.run(surfaces: nil) { _, session, view, path in
            let source = view.frameSource, target = session.textInputTarget
            let original = try XCTUnwrap(source.framebufferMapping)
            try Frame.update(UInt64(4), offset: 24, path: path)
            source.frameReader.clock = { 0 }
            source.frameReader.loadSequence = { pointer in
                let sequence = HvfFramebufferFrameReader.acquireSequence(pointer)
                if sequence == 4 {
                    // The reader saw the previous even sequence; the new header isn't ready yet.
                    do {
                        try Frame.update(UInt64(5), offset: 24, path: path)
                        try Frame.update(UInt32(2), offset: 8, path: path)
                    } catch { XCTFail("\(error)") }
                }
                return sequence
            }
            source.frameReader.pause = { writing, _ in
                XCTAssertTrue(writing())
                do {
                    try Frame.update(UInt32(1), offset: 8, path: path)
                    try Frame.update(UInt64(6), offset: 24, path: path)
                } catch { XCTFail("\(error)") }
            }
            XCTAssertEqual(view.refreshFrame(at: 1), .presented(sequence: 6, previous: 2, published: 0))
            XCTAssertTrue(source.framebufferMapping === original)
            XCTAssertEqual(session.textInputTarget, target)
        }
    }

    /// Interleave a publication at the start of each read, after the mapping has been checked.
    private func refresh(_ view: FBLayerView, beforeRead: @escaping (Int) throws -> Void) -> HvfDisplayTick {
        var reads = 0
        view.frameSource.frameReader.clock = {
            reads += 1
            do { try beforeRead(reads) } catch { XCTFail("\(error)") }
            return 0
        }
        defer { view.frameSource.frameReader = .init() }
        return view.refreshFrame(at: 1)
    }

    private static func grow(_ path: URL, height: UInt32, sequence: UInt64 = 4, offset: UInt64 = 68) throws {
        try Frame.update(UInt32(0xffaabbcc), offset: offset, path: path)
        try Frame.update(sequence - 1, offset: 24, path: path)
        try Frame.update(height, offset: 12, path: path)
        try Frame.update(sequence, offset: 24, path: path)
    }
}
