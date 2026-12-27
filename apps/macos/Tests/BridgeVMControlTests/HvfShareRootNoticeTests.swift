import Combine
import Foundation
import XCTest
@testable import BridgeVMControl

/// The share-root warning follows the runtime's exact raw notices; it is informational only.
final class HvfShareRootNoticeTests: XCTestCase {
    private let blocked = "BVAGENT SHARE root-state blocked"
    private let ready = "BVAGENT SHARE root-state ready"

    @MainActor
    private func session() -> HvfEngineSession {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = HvfEngineConfig(targetDiskPath: root.appendingPathComponent("disk").path,
            uefiVarsPath: root.appendingPathComponent("vars").path, evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: false, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("agent.ctl").path)
        return HvfEngineSession(config: config, repoRoot: root) { _ in false }
    }

    @MainActor
    private func feed(_ session: HvfEngineSession, _ lines: [String]) {
        for event in BvAgentEvent.parse(lines: lines) { session.handle(event) }
    }

    /// Sharing turned off at Start (the saved folder unusable then) stays off for the whole run: an in-process
    /// reboot keeps the same VMM and a recreated one starts from the same manifest, and only the app says so,
    /// once at Start. A Windows restart used to clear the notice while sharing stayed off.
    @MainActor
    func testShareOffForThisStartStaysThroughWindowsRestarts() {
        let session = session()
        session.resetObservedRuntimeState(clearEvents: true)
        session.append(.unknown(HvfEngineConfig.shareUnavailableMessage))
        XCTAssertEqual(session.shareRootNotice.displayed?.text, HvfEngineConfig.shareUnavailableMessage)
        feed(session, [HvfGuestResetRecord.inProcessRebootPrefix + "1/8"])
        XCTAssertEqual(session.shareRootNotice.displayed?.text, HvfEngineConfig.shareUnavailableMessage, "in-process reboot")
        feed(session, [HvfGuestResetRecord.processRecreation])
        XCTAssertEqual(session.shareRootNotice.displayed?.text, HvfEngineConfig.shareUnavailableMessage, "recreated helper")
        session.resetObservedRuntimeState(clearEvents: true)
        XCTAssertNil(session.shareRootNotice.displayed, "a new run starts afresh")
    }

    @MainActor
    func testRecoveredWindowsCopyClearsOnlyItsOwnLowSpaceWarning() {
        let session = session()
        let name = "Work files/doc.bin"
        feed(session, ["BVAGENT SHARE skip Other/doc.bin low-space 5000000",
                       "BVAGENT SHARE write-refused \(name) No space left on device (os error 28)",
                       "BVAGENT SHARE skip \(name) low-space 6000000",
                       "BVAGENT SHARE del-skipped \(name) mac-changed"])
        let notice = session.shareRootNotice
        XCTAssertEqual(notice.lowSpace?.count, 2)

        // A successful recovery saves a sibling and reports the full path only on the skip line.
        feed(session, ["BVAGENT SHARE conflict kept-mac=doc.bin windows-copy=doc (Windows copy).bin",
                       "BVAGENT SHARE skip \(name) mac-changed\r"])
        XCTAssertEqual(notice.lastRecoveredCopy, "doc (Windows copy).bin")
        XCTAssertEqual(notice.lowSpace?.count, 1)
        XCTAssertEqual(notice.lowSpace?.last, "Other/doc.bin")
        feed(session, ["BVAGENT SHARE guest->host Other/doc.bin bytes=5000000 t=12"])
        XCTAssertNil(session.sharedFolderNotice)
        XCTAssertNotNil(notice.recoveredCopyNotice)
    }

    @MainActor
    func testExactMarkersWithOptionalCarriageReturnChangeStateAndVariantsDoNot() {
        let notice = HvfShareRootNotice()
        for variant in [blocked + " ", " " + blocked, blocked + "\r\r", "BVAGENT SHARE root-state BLOCKED",
                        blocked + " t=1", "BVAGENT SHARE root-state", "BVAGENT  SHARE root-state blocked"] {
            notice.consume(.unknown(variant))
            XCTAssertFalse(notice.isBlocked, variant)
        }
        notice.consume(.unknown(blocked + "\r"))
        XCTAssertTrue(notice.isBlocked)
        for variant in [ready + " ", ready + "\r\r", "BVAGENT SHARE root-state READY", ready + " t=2"] {
            notice.consume(.unknown(variant))
            XCTAssertTrue(notice.isBlocked, variant)
        }
        notice.consume(.unknown(ready))
        XCTAssertFalse(notice.isBlocked)
        notice.consume(.unknown(blocked))
        XCTAssertTrue(notice.isBlocked)
        notice.consume(.unknown(ready + "\r"))
        XCTAssertFalse(notice.isBlocked)
    }

    @MainActor
    func testMarkersInsideCommandOutputFramesLeaveStateUnchanged() {
        let session = session()
        feed(session, ["BVAGENT CMD type notes.txt exit=0", blocked, "BVAGENT END type notes.txt"])
        XCTAssertFalse(session.shareRootNotice.isBlocked)
        feed(session, [blocked])
        XCTAssertTrue(session.shareRootNotice.isBlocked)
        feed(session, ["BVAGENT CMD type notes.txt exit=0", ready, "BVAGENT END type notes.txt"])
        XCTAssertTrue(session.shareRootNotice.isBlocked)
    }

    @MainActor
    func testMarkersInCommandOutputSplitAcrossPollsLeaveStateUnchanged() throws {
        let session = session()
        let root = URL(fileURLWithPath: session.config.evidenceDir)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("run.log")
        try Data().write(to: log)
        func poll(_ lines: [String]) throws {
            let handle = try FileHandle(forWritingTo: log)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(lines.map { $0 + "\n" }.joined().utf8))
            session.poll()
        }
        try poll(["BVAGENT CMD type notes.txt exit=0"])
        try poll([blocked, "BVAGENT END type notes.txt"])
        XCTAssertFalse(session.shareRootNotice.isBlocked)
        XCTAssertEqual(session.events.last, .commandOutput(label: "type notes.txt", body: blocked))
        try poll([blocked])
        XCTAssertTrue(session.shareRootNotice.isBlocked)
        try poll(["BVAGENT CMD type notes.txt exit=0", "first line"])
        try poll([ready])
        try poll(["BVAGENT END type notes.txt"])
        XCTAssertTrue(session.shareRootNotice.isBlocked, "printed text does not hide a real deferral")
        XCTAssertEqual(session.events.last, .commandOutput(label: "type notes.txt", body: "first line\n" + ready))
    }

    @MainActor
    func testGuestResetRecordClearsTheNoticeButCommandOutputTextDoesNot() {
        let session = session()
        feed(session, [blocked])
        feed(session, ["BVAGENT CMD echo exit=0", HvfGuestResetRecord.processRecreation, "BVAGENT END echo"])
        XCTAssertTrue(session.shareRootNotice.isBlocked)
        feed(session, [HvfGuestResetRecord.processRecreation + "\r"])
        XCTAssertFalse(session.shareRootNotice.isBlocked)
        feed(session, [blocked, "PSCI SYSTEM_RESET: reboot 1/8"])
        XCTAssertFalse(session.shareRootNotice.isBlocked)
        feed(session, [blocked, "PSCI SYSTEM_RESET: reboot one/8"])
        XCTAssertTrue(session.shareRootNotice.isBlocked)
    }

    @MainActor
    func testPublicationHappensOnlyForActualStateChanges() {
        let notice = HvfShareRootNotice()
        var published: [Bool] = []
        var willChange = 0
        let values = notice.$isBlocked.dropFirst().sink { published.append($0) }
        let changes = notice.objectWillChange.sink { willChange += 1 }
        defer { values.cancel(); changes.cancel() }
        notice.reset()
        notice.consume(.unknown(ready))
        notice.consume(.unknown(blocked))
        notice.consume(.unknown(blocked + "\r"))
        notice.consume(.unknown("unrelated"))
        notice.consume(.unknown(ready))
        notice.consume(.unknown(ready))
        notice.consume(.unknown(blocked))
        notice.reset()
        notice.reset()
        XCTAssertEqual(published, [true, false, true, false])
        XCTAssertEqual(willChange, 4)
    }

    @MainActor
    func testTheNoticeOutlivesEvictionOfItsMarkerFromTheEventRing() {
        let session = session()
        session.append(.unknown(blocked))
        for index in 0..<600 { session.append(.unknown("noise \(index)")) }
        XCTAssertEqual(session.events.count, 500)
        XCTAssertFalse(session.events.contains(.unknown(blocked)))
        XCTAssertTrue(session.shareRootNotice.isBlocked)
    }

    @MainActor
    func testNewStartsResetAndMarkStoppedResetsOnlyWhenItsGuardAdmits() {
        let session = session()
        for clearEvents in [false, true] {
            session.append(.unknown(blocked))
            XCTAssertTrue(session.shareRootNotice.isBlocked)
            session.resetObservedRuntimeState(clearEvents: clearEvents)
            XCTAssertFalse(session.shareRootNotice.isBlocked, "clearEvents=\(clearEvents)")
        }
        session.append(.unknown(blocked))
        session.runtimeTransitionInProgress = true
        session.markStopped()
        XCTAssertTrue(session.shareRootNotice.isBlocked)
        session.runtimeTransitionInProgress = false
        session.markStopped()
        XCTAssertFalse(session.shareRootNotice.isBlocked)
        XCTAssertEqual(session.connectionState, .stopped)
    }
}
