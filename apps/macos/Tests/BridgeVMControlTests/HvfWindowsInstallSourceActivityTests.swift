import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfWindowsInstallSourceActivityTests: XCTestCase {
    func testSourceActivityTracksTheBuilderAndClearsForRetry() {
        let session = HvfWindowsInstallSession(plan: HvfWindowsInstallTestSupport.plan())
        session.stage = .preparingSource
        session.appendLog("[build-src] copying ISO tree (only what starts Windows PE)")
        XCTAssertEqual(session.sourceActivity, "Copying setup files from the ISO…")
        session.appendLog("[build-src] copying the Windows image")
        for index in 0...400 { session.appendLog("WIM output \(index)") }
        XCTAssertEqual(session.logLines.count, 400)
        XCTAssertEqual(session.sourceActivity, "Copying Windows from the ISO…")
        session.appendLog("[build-src] copied 50% of the Windows image")
        XCTAssertEqual(session.sourceActivity, "Copying Windows from the ISO… 50%")
        session.appendLog("[build-src] finishing installation media")
        session.appendLog("[build-src] DONE: scripted installer source at /private/example.raw")
        XCTAssertEqual(session.sourceActivity, "Finishing installation media…")

        session.start()
        session.appendLog("[build-src] copying ISO tree (only what starts Windows PE)")
        XCTAssertNil(session.sourceActivity)
    }
}
