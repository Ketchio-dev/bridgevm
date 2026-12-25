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
        session.appendLog("[build-src] copied 17% of the Windows image")
        XCTAssertEqual(session.sourceActivity, "Copying Windows from the ISO… 17%")

        session.start()
        session.appendLog("[build-src] copying ISO tree (only what starts Windows PE)")
        XCTAssertNil(session.sourceActivity)
    }
}
