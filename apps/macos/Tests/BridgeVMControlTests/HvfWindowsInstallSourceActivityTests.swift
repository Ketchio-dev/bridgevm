import BridgeVMRuntimeIO
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfWindowsInstallSourceActivityTests: XCTestCase {
    func testSourceActivityTracksTheBuilderAndClearsForRetry() {
        let session = HvfWindowsInstallSession(plan: HvfWindowsInstallTestSupport.plan())
        session.stage = .preparingSource
        session.appendLog("[build-src] copying ISO tree (only what starts Windows PE)")
        XCTAssertEqual(session.sourceActivity, "Copying setup files from the ISO…")
        session.appendLog("[build-src] splitting install.wim -> install.swm/install*.swm (<3800MB each)")
        for index in 0...400 { session.appendLog("WIM output \(index)") }
        XCTAssertEqual(session.logLines.count, 400)
        XCTAssertEqual(session.sourceActivity, "Splitting the Windows installation image…")
        for line in LineAccumulator().append(Data("\rSplitting WIM: 0 MiB of 7083 MiB (0%) written, part 1 of 2\rSplitting WIM: 1204 MiB of 7083 MiB (17%) written, part 1 of 2\r".utf8)) {
            session.appendLog(line)
        }
        XCTAssertEqual(session.sourceActivity, "Splitting the Windows installation image… 17%")
        XCTAssertEqual(session.logLines.last, "WIM output 400", "progress stays out of the log")
        session.appendLog("[build-src] verifying payload + boot files")
        XCTAssertEqual(session.sourceActivity, "Verifying installation files…")

        session.start()
        session.appendLog("[build-src] copying ISO tree (only what starts Windows PE)")
        XCTAssertNil(session.sourceActivity)
    }
}
