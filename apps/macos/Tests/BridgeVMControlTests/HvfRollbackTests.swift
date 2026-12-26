import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfRollbackTests: XCTestCase {
    func testCloneFailureDoesNotAssumeTheDriveFormat() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.rollbackEnabled = true
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.handle(.unknown("BVROLLBACK failed: the VM's drive can't clone files"))
        let message = try XCTUnwrap(session.runtimeFailureText)
        XCTAssertFalse(message.contains("isn’t APFS"), message)
        XCTAssertTrue(message.contains("turn off Discard changes at shutdown"), message)
        XCTAssertEqual(session.startRemedy, .settings)
    }

    func testRollbackFailureInFinalLogBatchStillExplainsWhyTheVMStopped() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.rollbackEnabled = true
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let log = session.config.runLogURL
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("BVROLLBACK failed: can't clone files /private/disk\n".utf8).write(to: log)
        session.connectionState = .booting
        session.markStopped()
        XCTAssertEqual(session.runtimeFailureText, HvfRollback.cloneFailure)
    }

    func testTheSavedChoiceStartsWindowsOnCopiesAndWaitsForASuspendedWindows() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let copies = HvfRollback.directory(bundlePath: saved.bundlePath)
        func arguments() -> [String] {
            session.config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p")
        }
        XCTAssertFalse(arguments().contains("--helper-rollback-dir"))
        XCTAssertTrue(session.applyRollbackToggle(true) == (true, nil))
        XCTAssertEqual(library.latestConfiguration(for: saved).rollbackEnabled, true)
        let option = try XCTUnwrap(arguments().firstIndex(of: "--helper-rollback-dir"))
        XCTAssertEqual(arguments()[option + 1], copies.path)

        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        let state = HvfSuspend.stateURL(bundlePath: saved.bundlePath)
        try Data("state".utf8).write(to: state)
        XCTAssertFalse(session.canChange(.machine))
        let notice = try XCTUnwrap(HvfVMSettingsSheet(session: session).runningNoticeText)
        XCTAssertTrue(notice.contains("copy important files outside the VM"), notice)
        XCTAssertFalse(library.admitLibraryAction(library.latestConfiguration(for: saved), action: .move))
        XCTAssertTrue(library.moveError?.contains("copy important files outside the VM") == true)
        XCTAssertEqual(session.addDataDisk(gib: 1), notice)
        XCTAssertEqual(HvfWindowsSnapshotCard(config: session.config, session: session).statusText, notice)
        XCTAssertTrue(session.applyRollbackToggle(false) == (true, notice))
        let warning = HvfSuspend.discardWarning(for: library.latestConfiguration(for: saved))
        XCTAssertTrue(warning.contains("including saved files"))
        XCTAssertTrue(warning.contains("any changes"))
        XCTAssertFalse(HvfSuspend.discardWarning(for: saved).contains("temporary system disk"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copies.path), "the suspended Windows continues on them")
        try FileManager.default.removeItem(at: state)

        XCTAssertTrue(session.applyRollbackToggle(false) == (false, nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copies.path), "a killed session's copies go")
        XCTAssertNil(library.latestConfiguration(for: saved).rollbackEnabled)
    }
}
