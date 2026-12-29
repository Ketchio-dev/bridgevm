import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfDiskReclaimTests: XCTestCase {
    func testSettingsSearchIncludesReclaimForWindows() {
        XCTAssertEqual(HvfVMSettingsSheet.Destination.matches("reclaim space"), [.disk])
        XCTAssertTrue(HvfVMSettingsSheet.Destination.matches("reclaim space", linux: true).isEmpty)
    }

    func testOneRequestAtATimeWithResultsOnlyForThisBoot() async throws {
        let fixture = try LibraryMoveSelectionAssets()
        let saved = try fixture.configuration("work", kind: "hvf-engine")
        let config = try XCTUnwrap(HvfEngineConfig.libraryVM(saved, rootURL: fixture.libraryRoot))
        let session = HvfEngineSession(config: config, repoRoot: fixture.repository, processIsRunning: { _ in false })
        XCTAssertNil(session.reclaimDiskSpace())
        session.connectionState = .connected(host: "WIN")
        session.serviceStarted = true
        session.config.rollback = true
        XCTAssertNil(session.reclaimDiskSpace(), "the disk is a temporary copy")
        session.config.rollback = false

        var received = ""
        let before = try XCTUnwrap(LibraryDiskUsage.read(saved)?.allocated)
        let task = try XCTUnwrap(session.reclaimDiskSpace { command, _ in
            received = command
            return ("BVRETRIM done\r\n", 0)
        })
        XCTAssertEqual(session.diskSyncNotice.reclaim, .working)
        XCTAssertNil(session.reclaimDiskSpace(), "one command at a time")
        await task.value
        XCTAssertEqual(try HvfGuestCommand.normalizeShell(received).get(), received)
        let encoded = try XCTUnwrap(received.components(separatedBy: "-EncodedCommand ").last)
        let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
        let script = try XCTUnwrap(String(data: bytes, encoding: .utf16LittleEndian))
        XCTAssertTrue(script.contains("$env:SystemDrive"))
        XCTAssertTrue(script.contains(" -ReTrim "))
        XCTAssertEqual(session.diskSyncNotice.reclaim, .finished(allocatedBefore: before))

        let failed = try XCTUnwrap(session.reclaimDiskSpace { _, _ in ("", -1) })
        await failed.value
        XCTAssertEqual(session.diskSyncNotice.reclaim, .unconfirmed)
        let stale = try XCTUnwrap(session.reclaimDiskSpace { _, _ in
            session.guestBootChanged()
            return ("BVRETRIM done", 0)
        })
        await stale.value
        XCTAssertEqual(session.diskSyncNotice.reclaim, .idle)
    }

    func testUnsupportedDiskRemainsUnavailableAfterDismissingItsNotice() throws {
        let fixture = try LibraryMoveSelectionAssets()
        let saved = try fixture.configuration("work", kind: "hvf-engine")
        let config = try XCTUnwrap(HvfEngineConfig.libraryVM(saved, rootURL: fixture.libraryRoot))
        let session = HvfEngineSession(config: config, repoRoot: fixture.repository, processIsRunning: { _ in false })
        session.connectionState = .connected(host: "WIN")
        session.serviceStarted = true
        session.diskSyncNotice.consume(.diskTrimUnsupported)
        session.diskSyncNotice.dismissTrimUnsupported()
        XCTAssertNil(session.reclaimDiskSpace())
        XCTAssertEqual(session.reclaimUnavailable, HvfDiskSyncNotice.trimText)
    }

    func testDiskMayShrinkAfterWindowsAlreadyConfirmedTheRequest() {
        let reply = HvfDiskReclaim.finished(allocatedBefore: 128 << 20)
        XCTAssertFalse(reply.message(allocatedNow: 129 << 20).contains("less"))
        XCTAssertTrue(reply.message(allocatedNow: 64 << 20).contains("64 MiB less"))
    }
}
