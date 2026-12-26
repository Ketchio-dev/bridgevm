import XCTest
@testable import BridgeVMControl

/// A disk with nothing to start (or Windows for x64 PCs) left the window on the firmware's own lines
/// with no sentence. The probe's `BVBOOT no-bootable-disk` line now shows one.
@MainActor
final class HvfBootFailureNoticeTests: XCTestCase {
    func testReplacingAMovedLinuxInstallerClearsTheOldBootFailure() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config("fedora")
        saved.bootMode = HvfLinuxGuest.bootMode
        saved.isoPath = fixture.root.appendingPathComponent("missing.iso").path
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .booting
        session.append(.unknown("BVBOOT no-bootable-disk"))
        XCTAssertTrue(try XCTUnwrap(session.bootFailureNotice.text).contains("Settings > Disk"))
        session.markStopped()

        let iso = fixture.root.appendingPathComponent("moved.iso")
        try (Data(count: 0x8001) + Data("CD001".utf8)).write(to: iso)
        XCTAssertNotNil(session.applyInstallerISO(iso.path, publish: { _, _ in
            .notPublished(CocoaError(.fileWriteOutOfSpace))
        }))
        XCTAssertNotNil(session.bootFailureNotice.text)
        XCTAssertNil(session.applyInstallerISO(iso.path))
        XCTAssertEqual(session.config.installerISO, iso.path)
        XCTAssertNil(session.bootFailureNotice.text)

        session.append(.unknown("BVBOOT no-bootable-disk"))
        XCTAssertNil(session.applyInstallerISO(iso.path))
        XCTAssertNotNil(session.bootFailureNotice.text, "Choosing the same ISO changed nothing")
        XCTAssertNil(session.applyInstallerISO(nil))
        XCTAssertNil(session.bootFailureNotice.text)
    }

    func testLinuxRestartLeavesThePreviousBootFailureBehind() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.config.linuxGuest = true
            let failure = BvAgentEvent.unknown("BVBOOT no-bootable-disk")
            session.handle(failure)
            XCTAssertTrue(try XCTUnwrap(session.bootFailureNotice.text).contains("matching UEFI variables file"))
            session.handle(.unknown(HvfGuestResetRecord.processRecreation))
            XCTAssertNil(session.bootFailureNotice.text)

            session.handle(failure)
            XCTAssertNotNil(session.bootFailureNotice.text, "The new boot can report its own problem")
        }
    }

    func testTheFirmwareFindingNothingToStartIsExplained() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = HvfEngineConfig(targetDiskPath: "disk", uefiVarsPath: "vars", evidenceDir: "unused",
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: false, shareHostDir: nil,
            shareGuestDir: nil, virtioNet: false, virtioGpu3d: false, nvmeBufferedIO: false,
            ctlFilePath: "unused/agent.ctl")
        let session = HvfEngineSession(config: engine, repoRoot: root) { _ in false }
        for event in BvAgentEvent.parse(lines: ["BVBOOT no-bootable-disk loader=other-cpu\r"]) {
            session.append(event)
        }
        XCTAssertEqual(session.bootFailureNotice.text,
            "Windows can’t start because this disk has Windows for Intel or AMD PCs. Create a VM with Windows 11 for Arm instead.")
        session.resetObservedRuntimeState(clearEvents: true)
        XCTAssertNil(session.bootFailureNotice.text, "a new run starts without it")
        session.append(.unknown("BVBOOT no-bootable-disk"))
        XCTAssertEqual(session.bootFailureNotice.text,
            "Windows can’t start because this VM’s disk has nothing to start. In a new VM, import a disk that has Windows 11 for Arm, or install Windows.")
        session.bootFailureNotice.dismiss()
        XCTAssertTrue(session.bootFailureNotice.dismissed)
    }
}
