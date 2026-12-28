import AppKit
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfScreenPreviewsTests: XCTestCase {
    /// A padded BVFB frame with two colors. XRGB's unused byte may vary even on a blank screen.
    private func writeScreen(_ session: HvfEngineSession, blank: Bool = false, sequence: UInt64, width: Int = 2) throws {
        let stride = width * 4 + 8
        var frame = Data(count: 64 + stride * 2)
        func put(_ value: UInt32, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { frame.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        for (offset, value): (Int, UInt32) in [(0, 0x42564642), (4, 1), (8, UInt32(width)), (12, 2), (16, UInt32(stride))] {
            put(value, at: offset)
        }
        for row in [64, 64 + stride] {
            for x in 0..<width {
                put(x < width / 2 ? 0xff112233 : blank ? 0x00112233 : 0x00ddeeff, at: row + x * 4)
            }
        }
        withUnsafeBytes(of: sequence.littleEndian) { frame.replaceSubrange(24..<32, with: $0) }
        try FileManager.default.createDirectory(atPath: session.config.evidenceDir, withIntermediateDirectories: true)
        try frame.write(to: URL(fileURLWithPath: session.config.evidenceDir + "/display.fb"), options: .atomic)
    }

    private func launchSession(_ session: HvfEngineSession, using runner: HvfOwnedRuntimeControllerTests.Fixture) {
        let controller = HvfOwnedRunController(runner.spawn(session.config))
        session.ownedController = controller
        session.ownedProcessIdentity = controller.identity
        session.connectionState = .booting
    }

    func testOptInKeepsANonblankScreenAcrossLaunchAndOptOutDeletesIt() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let probe = HvfClipboardSyncProbe()
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let previews = HvfScreenPreviews.shared
        try writeScreen(session, sequence: 2)
        let runner = try HvfOwnedRuntimeControllerTests.Fixture(); defer { runner.clean() }
        launchSession(session, using: runner)
        XCTAssertNil(previews.poll(session, at: 0), "no capture by default")
        session.ownedController = nil
        session.connectionState = .stopped
        XCTAssertNil(session.setLibraryScreenPreview(true))
        let enabled = library.latestConfiguration(for: saved)
        let file = try XCTUnwrap(HvfScreenPreviews.file(for: enabled, root: fixture.root))
        XCTAssertNil(enabled.windowsCloneRegistration(slug: "copy", name: "Copy", bundle: fixture.root).libraryScreenPreview)
        XCTAssertNil(previews.poll(session, at: 0), "don't sample a stopped VM's stale framebuffer")
        launchSession(session, using: runner)
        await previews.poll(session, at: 0)?.value
        let first = try XCTUnwrap(previews.images[file])
        try writeScreen(session, blank: true, sequence: 4)
        await previews.poll(session, at: 2)?.value
        XCTAssertTrue(previews.images[file] === first, "blank shutdown screens don't replace the desktop")
        try writeScreen(session, sequence: 6, width: 896)
        XCTAssertNil(previews.poll(session, at: 3))
        await previews.poll(session, at: 4)?.value
        XCTAssertEqual(previews.images[file]?.width, 448)
        try await runner.exit()
        session.ownedController?.tick()
        XCTAssertNil(previews.poll(session, at: 6), "process exit can precede the final stdout event")
        session.ownedController?.receive(.complete(failure: nil))
        session.markStopped()
        let later = HvfScreenPreviews()
        later.load(file)
        XCTAssertEqual(later.images[file]?.width, 448)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        probe.running = true
        XCTAssertNotNil(session.setLibraryScreenPreview(false))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "a refused change leaves the picture alone")
        probe.running = false
        XCTAssertNil(session.setLibraryScreenPreview(false))
        XCTAssertNil(previews.images[file])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        later.load(file)
        XCTAssertNil(later.images[file], "don't show the previous VM if the folder is reused")
    }

    func testExitWithoutCompletionRestoresTheLastSavedScreen() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        var saved = fixture.config(); saved.libraryScreenPreview = UUID(); fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let previews = HvfScreenPreviews(), file = try XCTUnwrap(HvfScreenPreviews.file(for: saved, root: fixture.root))
        let runner = try HvfOwnedRuntimeControllerTests.Fixture(); defer { runner.clean() }
        launchSession(session, using: runner)
        try writeScreen(session, sequence: 2, width: 16)
        await previews.poll(session, at: 0)?.value
        previews.stopped(session)
        let original = try Data(contentsOf: file)

        launchSession(session, using: runner)
        try writeScreen(session, sequence: 2, width: 32)
        await previews.poll(session, at: 2)?.value
        XCTAssertEqual(previews.images[file]?.width, 32)
        try await runner.exit()
        session.ownedController?.outputDidEnd()
        XCTAssertNil(previews.poll(session, at: 4))
        XCTAssertFalse(previews.isLive(file))
        XCTAssertEqual(previews.images[file]?.width, 16)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testAnAttachmentOrOtherBootDiskCannotPublishAScreenForThisVM() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        var saved = fixture.config(); saved.libraryScreenPreview = UUID(); fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let previews = HvfScreenPreviews()
        session.connectionState = .booting
        session.attachedToExistingProcess = true
        try writeScreen(session, sequence: 2)
        XCTAssertNil(previews.poll(session, at: 0), "an attachment can have a stale framebuffer")
        session.attachedToExistingProcess = false
        let runner = try HvfOwnedRuntimeControllerTests.Fixture(); defer { runner.clean() }
        var launch = session.config
        launch.targetDiskPath = fixture.root.appendingPathComponent("other.raw").path
        session.ownedController = HvfOwnedRunController(runner.spawn(launch))
        session.ownedProcessIdentity = session.ownedController?.identity
        XCTAssertNil(previews.poll(session, at: 3), "use the frozen launch, not the editors")

        // A rollback resume reuses the original copies, which could have come from Advanced Controls.
        let state = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: state)
        session.config.rollback = true
        session.guiStartOperation = HvfGUIStartOperation(configuration: session.config)
        try FileManager.default.removeItem(at: state)
        launchSession(session, using: runner)
        XCTAssertNil(previews.poll(session, at: 6))
    }

    func testAReplacementRegistrationDoesNotReceiveTheOldVMsScreen() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        var saved = fixture.config(); saved.libraryScreenPreview = UUID(); fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let previews = HvfScreenPreviews(), file = try XCTUnwrap(HvfScreenPreviews.file(for: saved, root: fixture.root))
        let runner = try HvfOwnedRuntimeControllerTests.Fixture(); defer { runner.clean() }
        launchSession(session, using: runner)
        try writeScreen(session, sequence: 2)
        await previews.poll(session, at: 0)?.value
        XCTAssertNotNil(previews.images[file])
        var replacement = saved
        replacement.bundlePath = fixture.root.appendingPathComponent("replacement").path
        replacement.libraryScreenPreview = nil
        fixture.save(replacement)
        library.reload()
        previews.stopped(session)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(previews.images[file])
    }

    func testTurningOffDiscardChangesRestoresTheSavedPreviewWithoutReopeningTheLibrary() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        var saved = fixture.config(); saved.libraryScreenPreview = UUID(); fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let file = try XCTUnwrap(HvfScreenPreviews.file(for: saved, root: fixture.root))
        let previews = HvfScreenPreviews.shared
        defer { previews.clear(file) }
        func run(width: Int) async throws {
            let runner = try HvfOwnedRuntimeControllerTests.Fixture(); defer { runner.clean() }
            launchSession(session, using: runner)
            try writeScreen(session, sequence: 2, width: width)
            await previews.poll(session, at: 0)?.value
            XCTAssertEqual(previews.images[file]?.width, width)
            XCTAssertTrue(previews.isLive(file))
            try await runner.exit()
            session.ownedController?.receive(.complete(failure: nil))
            session.markStopped()
        }
        try await run(width: 16)
        let original = try Data(contentsOf: file)
        XCTAssertTrue(session.applyRollbackToggle(true) == (true, nil))
        try await run(width: 32)
        XCTAssertFalse(previews.isLive(file))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertTrue(session.applyRollbackToggle(false) == (false, nil))
        // LibraryVMScreen only calls load when the preview URL changes.
        XCTAssertEqual(HvfScreenPreviews.file(for: library.latestConfiguration(for: saved), root: fixture.root), file)
        XCTAssertEqual(previews.images[file]?.width, 16)
    }

    func testDiscardedScreenCannotReachTheNextRunEvenIfAReadFinishesLate() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        var saved = fixture.config(); saved.libraryScreenPreview = UUID(); saved.rollbackEnabled = true; fixture.save(saved)
        let library = fixture.library()
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let previews = HvfScreenPreviews(), file = try XCTUnwrap(HvfScreenPreviews.file(for: saved, root: fixture.root))
        let runner = try HvfOwnedRuntimeControllerTests.Fixture(); defer { runner.clean() }
        launchSession(session, using: runner)
        try writeScreen(session, sequence: 2)
        await previews.poll(session, at: 0)?.value
        XCTAssertNotNil(previews.images[file])
        try writeScreen(session, sequence: 4)
        let pending = try XCTUnwrap(previews.poll(session, at: 2))
        previews.stopped(session)
        XCTAssertNil(previews.images[file])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        session.config.rollback = false
        launchSession(session, using: runner)
        let next = try XCTUnwrap(previews.poll(session, at: 3))
        try writeScreen(session, blank: true, sequence: 6)
        await pending.value
        await next.value
        previews.stopped(session)
        XCTAssertNil(previews.images[file])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
