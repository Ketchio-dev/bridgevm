#if canImport(AppKit)
import Foundation
import XCTest
@testable import BridgeVMControl

/// The VM's "Windows 커서를 Mac 커서로 표시" setting.
@MainActor
final class HvfHardwareCursorSettingTests: XCTestCase {
    private typealias Install = HvfDisplayDriverInstall

    private func session(_ fixture: HvfRuntimeSessionStoreFixture, _ probe: HvfClipboardSyncProbe,
                         driver: Bool = true) throws -> (LibraryModel, VMConfig, HvfEngineSession) {
        var saved = fixture.config()
        saved.virtioDisplayDriverInstalled = driver ? true : nil
        fixture.save(saved)
        let library = fixture.library(probe: probe)
        return (library, saved, try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved)))
    }

    /// Shown with the VirtIO display driver only; saved in vm.json like the other per-VM settings, only
    /// while the VM is stopped; on leaves no key at all.
    func testTheSettingIsSavedWhileStoppedAndOnLeavesNoKey() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let (library, saved, session) = try session(fixture, probe)
        XCTAssertTrue(session.guestHardwareCursorWanted, "an absent key is on")

        session.connectionState = .connected(host: "guest")
        XCTAssertEqual(session.applyHardwareCursorToggle(false).message, "Shut down Windows before changing this setting.")
        XCTAssertNil(library.latestConfiguration(for: saved).hardwareCursor)

        session.connectionState = .stopped
        XCTAssertTrue(session.applyHardwareCursorToggle(false) == (false, nil))
        let latest = library.latestConfiguration(for: saved)
        XCTAssertEqual(latest.hardwareCursor, false)
        XCTAssertTrue(library.hvfRuntimeDetailSession(for: latest) === session, "rebound in place")
        XCTAssertNil(library.operationError)
        XCTAssertFalse(session.guestHardwareCursorWanted)

        XCTAssertTrue(session.applyHardwareCursorToggle(true) == (true, nil))
        XCTAssertNil(library.latestConfiguration(for: saved).hardwareCursor)
    }

    func testDiscardReappliesOffOncePerTemporaryDisk() throws {
        try checkOffCommands(temporary: true)
    }

    func testSnapshotRestoreReappliesOffToTheRestoredWindows() throws {
        try checkOffCommands(temporary: false)
    }

    private func checkOffCommands(temporary: Bool) throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config()
        saved.virtioDisplayDriverInstalled = true
        saved.rollbackEnabled = temporary
        saved.clipboardSyncEnabled = false
        saved.printToMac = false
        saved.openGuestFilesOnMac = false
        saved.openGuestLinksOnMac = false
        fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertNil(session.applyHardwareCursorToggle(false).message)
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        try FileManager.default.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: session.agentSeenMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
        for run in 1...2 {
            // Both native CLI and GUI restore remove the prior disk’s service marker.
            if run == 2 && !temporary { try FileManager.default.removeItem(at: session.agentSeenMarker) }
            try Data().write(to: control)
            session.resetObservedRuntimeState(clearEvents: true)
            session.beginOwnedInputBoot()
            for boot in 1...2 {
                if boot == 2 { session.handle(.unknown(HvfGuestResetRecord.processRecreation)) }
                session.handle(.ready(host: "WIN", tMs: 1))
                session.handle(.serviceStart(tMs: 2))
                let lines = try String(contentsOf: control, encoding: .utf8).split(separator: "\n")
                let context = "disk \(run), boot \(boot)"
                XCTAssertEqual(lines.filter { $0 == Install.hardwareCursorOffCommand }.count, 1, context)
                XCTAssertEqual(lines.filter { $0 == HvfGuestPrint.offCommand }.count, 1, context)
                XCTAssertEqual(lines.filter { $0 == HvfGuestFiles.removeCommand }.count, 1, context)
                XCTAssertEqual(lines.filter { $0 == HvfGuestLinks.removeCommand }.count, 1, context)
            }
            session.markStopped()
        }
    }

    /// Off: HWCursor=0 once at the next agent start, even with the device already showing an image, and
    /// never 1. Back on, the automatic HWCursor=1 returns; off again writes 0 again.
    func testOffWritesZeroOnceAtTheNextAgentStartAndNeverOne() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let (library, _, session) = try session(fixture, probe)  // the library saves and rebinds
        XCTAssertTrue(session.config.virtioGpu2d)
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        let cursor = URL(fileURLWithPath: session.config.evidenceDir + "/" + HvfGuestCursorFile.name)
        for directory in [control, cursor] {
            try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        // Printing to the Mac is on by default and sends its own line at each agent start (HvfGuestPrintTests).
        func sent() -> [String] {
            ((try? String(contentsOf: control, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
                .filter { !$0.hasPrefix(HvfGuestPrint.watchCommand) }
        }
        func agentStarts() {
            session.connectionState = .connected(host: "guest")
            session.handle(.serviceStart(tMs: 1))
        }
        func change(_ enabled: Bool) {
            session.connectionState = .stopped
            XCTAssertTrue(session.applyHardwareCursorToggle(enabled) == (enabled, nil))
        }
        let (on, off) = (Install.hardwareCursorCommand, Install.hardwareCursorOffCommand)

        change(false)
        try HvfGuestCursorFixture(shapeThisBoot: true).write(to: cursor)  // HWCursor=1 still in effect
        agentStarts()
        XCTAssertEqual(sent(), [off])
        agentStarts()  // a guest restart in the same app session: already written
        XCTAssertEqual(sent(), [off])

        try FileManager.default.removeItem(at: cursor)  // HWCursor=0 in effect: no image
        change(true)
        agentStarts()
        XCTAssertEqual(sent(), [off, on])
        change(false)
        agentStarts()
        XCTAssertEqual(sent(), [off, on, off])
        XCTAssertNil(library.operationError)
    }
}
#endif
