#if canImport(AppKit)
import AppKit
import XCTest
@testable import BridgeVMControl

/// The library's picture of each VM's newest screen (HvfScreenPreviews.swift).
@MainActor
final class HvfScreenPreviewsTests: XCTestCase {
    /// A 2x1 frame of two colors, or of one.
    private func writeScreen(_ session: HvfEngineSession, blank: Bool = false, sequence: UInt64) throws {
        var frame = Data(count: 72)
        for (offset, value): (Int, UInt32) in [(0, 0x42564642), (4, 1), (8, 2), (12, 1), (16, 8), (64, 0xff112233),
                                               (68, blank ? 0xff112233 : 0xffddeeff)] {
            withUnsafeBytes(of: value.littleEndian) { frame.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        withUnsafeBytes(of: sequence.littleEndian) { frame.replaceSubrange(24..<32, with: $0) }
        try FileManager.default.createDirectory(atPath: session.config.evidenceDir, withIntermediateDirectories: true)
        try frame.write(to: URL(fileURLWithPath: session.config.evidenceDir + "/display.fb"))
    }

    private func settle(_ previews: HvfScreenPreviews, _ path: String, differs from: CGImage?) async {
        for _ in 0..<100 where previews.images[path] === from { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    private func run(rollback: Bool) async throws -> (kept: Bool, shown: Bool) {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.config.rollback = rollback
        let previews = HvfScreenPreviews(), path = saved.bundlePath, file = HvfScreenPreviews.file(bundlePath: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)

        try writeScreen(session, sequence: 2)
        previews.poll(session, at: 0)
        XCTAssertNil(previews.images[path], "a stopped VM's old display file is not its screen")
        session.connectionState = .booting
        previews.poll(session, at: 0)
        await settle(previews, path, differs: nil)
        let first = try XCTUnwrap(previews.images[path])

        try writeScreen(session, blank: true, sequence: 4)
        previews.poll(session, at: 3)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(previews.images[path] === first, "a blank screen keeps the picture before it")
        try writeScreen(session, sequence: 6)
        previews.poll(session, at: 4)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(previews.images[path] === first, "not before two seconds")
        previews.poll(session, at: 6)
        await settle(previews, path, differs: first)
        XCTAssertFalse(previews.images[path] === first)

        session.connectionState = .stopped
        previews.stopped(session)
        let later = HvfScreenPreviews() // the app opened again
        later.load(bundlePath: path)
        let result = (FileManager.default.fileExists(atPath: file.path), previews.images[path] != nil)
        XCTAssertEqual(later.images[path] != nil, result.0)
        try? FileManager.default.removeItem(at: file)
        later.load(bundlePath: path)
        XCTAssertNil(later.images[path], "a new VM in a deleted one's folder")
        return result
    }

    func testTheNewestScreenIsShownAndKeptAfterWindowsStops() async throws {
        let result = try await run(rollback: false)
        XCTAssertTrue(result == (true, true))
    }

    func testAVMThatDiscardsItsChangesKeepsNoScreen() async throws {
        let result = try await run(rollback: true)
        XCTAssertTrue(result == (false, false))
    }
}
#endif
