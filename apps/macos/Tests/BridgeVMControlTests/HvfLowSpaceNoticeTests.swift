import Foundation
import XCTest
@testable import BridgeVMControl

/// The VM paused only once a write found the drive with its disk full; nothing warned before. The
/// session's poll now reads that drive's free space while Windows runs and says so in one sentence.
@MainActor
final class HvfLowSpaceNoticeTests: XCTestCase {
    func testCheckingCapacityLeavesTheMainThreadFreeForInput() async throws {
        let fixture = try HvfOwnedRuntimeFixture(readyForLaunch: false)
        defer { fixture.clean() }
        let session = fixture.session()
        let started = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        defer { finish.signal() }
        session.freeSpace = { _ in
            XCTAssertFalse(Thread.isMainThread)
            started.signal()
            if !Thread.isMainThread { _ = finish.wait(timeout: .now() + 5) }
            return 1
        }
        session.connectionState = .booting
        session.poll()
        let began = await waitOffCooperativePool(started, seconds: 2)
        XCTAssertTrue(began)
        XCTAssertNil(session.lowSpaceNotice.text)
        let prior = try XCTUnwrap(session.lowSpaceNotice.reading)
        session.resetObservedRuntimeState(clearEvents: false)
        session.connectionState = .booting
        finish.signal()
        await prior.value
        XCTAssertNil(session.lowSpaceNotice.text, "This result belonged to the previous run")
    }

    private func poll(_ session: HvfEngineSession) async {
        session.poll()
        await session.lowSpaceNotice.reading?.value
    }

    /// Below the threshold the notice shows; the poll reads at most every 30 s and only while the VM
    /// runs; space coming back clears it, and it does not come back this run, nor once dismissed.
    func testAPollWithLittleSpaceWarnsOnceAndSpaceComingBackClearsIt() async throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        let session = fixture.makeSession()
        var now: TimeInterval = 100
        session.ownedStartNow = { now }
        session.freeSpace = { _ in XCTFail("a stopped VM is not checked"); return nil }
        await poll(session)
        session.freeSpace = { _ in HvfLowSpaceNotice.threshold - 1 }

        session.connectionState = .booting
        await poll(session)
        let text = try XCTUnwrap(session.lowSpaceNotice.text)
        XCTAssertTrue(text.hasPrefix("Only "), text)
        // The fixture's disk is on no drive the host can name: the Mac's own wording.
        XCTAssertTrue(text.hasSuffix(" is left on your Mac. Windows pauses if it fills up, so free up space or delete snapshots."), text)
        session.freeSpace = { _ in XCTFail("at most every 30 s"); return nil }
        now += 29
        await poll(session)

        now += 1
        session.freeSpace = { _ in HvfLowSpaceNotice.threshold }
        await poll(session)
        XCTAssertNil(session.lowSpaceNotice.text, "space came back")
        now += 30
        session.freeSpace = { _ in 1 }
        await poll(session)
        XCTAssertNil(session.lowSpaceNotice.text, "once per run")

        session.resetObservedRuntimeState(clearEvents: false) // a new run
        session.connectionState = .booting
        await poll(session)
        XCTAssertNotNil(session.lowSpaceNotice.text, "a new run warns again")
        session.lowSpaceNotice.dismiss()
        now += 30
        await poll(session)
        XCTAssertNil(session.lowSpaceNotice.text, "dismissed for this run")
    }

    func testDisconnectReplacesTheLowSpaceEstimateWithoutReadingTheMissingDrive() async throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        let session = fixture.makeSession()
        var now: TimeInterval = 100
        session.ownedStartNow = { now }
        session.freeSpace = { _ in 1 }
        session.connectionState = .connected(host: "fixture")
        await poll(session)
        XCTAssertNotNil(session.lowSpaceNotice.text)

        session.volumeUnmounted(fixture.root)
        session.freeSpace = { _ in XCTFail("the drive is gone"); return nil }
        await poll(session)
        XCTAssertEqual(session.displayRunFailureText, HvfDriveDisconnect.text)
        XCTAssertNil(session.lowSpaceNotice.text, "don't wait for the next space check")
        now += HvfLowSpaceNotice.interval
        await poll(session)
        XCTAssertNil(session.lowSpaceNotice.text)
    }

    /// A confirmed full drive supersedes its earlier free-space estimate, not a warning for another drive.
    func testDiskFullPauseReplacesOnlyThatDrivesLowSpaceNotice() async throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        let session = fixture.makeSession()
        var now: TimeInterval = 100
        session.ownedStartNow = { now }
        session.freeSpace = { _ in HvfLowSpaceNotice.threshold - 1 }
        session.connectionState = .booting
        await poll(session)
        let warning = try XCTUnwrap(session.lowSpaceNotice.text)
        try fixture.appendLog("BVPAUSE paused\n")
        await poll(session)
        XCTAssertEqual(session.lowSpaceNotice.text, warning, "ordinary Pause")
        try fixture.appendLog("BVPAUSE resumed\nBVSTORAGE full errno=28 free=0 path=/System/Volumes/Data\n")
        await poll(session)
        XCTAssertEqual(session.lowSpaceNotice.text, warning, "wait for the pause")
        try fixture.appendLog("BVPAUSE paused\n")
        await poll(session)
        XCTAssertEqual(session.pause, .paused)
        XCTAssertNil(session.lowSpaceNotice.text, "the old estimate is stale now, before the next poll")
        XCTAssertEqual(session.pauseNotice, HvfEngineSession.diskFullNotice)
        try fixture.appendLog("BVPAUSE resumed\n")
        now += 30
        await poll(session)
        XCTAssertNil(session.lowSpaceNotice.text, "still once per run")
    }

    /// The system drive can recover while a full data drive keeps the VM paused.
    func testSpaceFreedDuringADiskFullPauseClearsTheLowSpaceNotice() async throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        let session = fixture.makeSession()
        var now: TimeInterval = 100
        session.ownedStartNow = { now }
        session.freeSpace = { _ in HvfLowSpaceNotice.threshold - 1 }
        session.connectionState = .booting
        await poll(session)
        XCTAssertNotNil(session.lowSpaceNotice.text)
        try fixture.appendLog("BVSTORAGE full errno=28 free=0 path=/Volumes/Other\nBVPAUSE paused\n")
        await poll(session)
        XCTAssertEqual(session.pause, .paused)
        XCTAssertEqual(session.pauseNotice, HvfEngineSession.fullDriveNotice("Other"))
        XCTAssertNotNil(session.lowSpaceNotice.text)
        session.freeSpace = { _ in 50_000_000_000 }
        now += 30
        await poll(session)
        XCTAssertNil(session.lowSpaceNotice.text, "space came back")
        session.freeSpace = { _ in 1 }
        now += 30
        await poll(session)
        XCTAssertNil(session.lowSpaceNotice.text, "a paused VM is not warned")
    }

    /// A VM on another drive names it; Foundation gives the startup disk's mount point as `/`.
    func testTheNoticeNamesADriveOtherThanTheMacsStartupDisk() {
        XCTAssertTrue(HvfLowSpaceNotice.text(free: 1, drive: "Mac SSD").contains(" is left on “Mac SSD”. Windows pauses"))
        XCTAssertNil(HvfVMDrive.name(mountPoint: "/"))
        XCTAssertEqual(HvfVMDrive.name(mountPoint: "/Volumes/Mac SSD"), "Mac SSD")
    }
}
