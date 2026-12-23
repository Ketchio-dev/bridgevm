import XCTest
@testable import BridgeVMControl

final class HvfGraphicsRuntimePresentationTests: XCTestCase {
    func testMissingPolicyIsBasicForNextLaunch() {
        let value = HvfGraphicsRuntimePresentation.classify(running: false, ownedRun: nil, saved3D: nil)
        XCTAssertEqual(value, .nextLaunchBasic)
        XCTAssertNil(value.label, "the standard display is the default and gets no dashboard line")
    }

    func testExternalRunningSessionDoesNotInheritSavedPolicy() {
        for savedPolicy in [nil, false, true] as [Bool?] {
            let value = HvfGraphicsRuntimePresentation.classify(running: true, ownedRun: nil, saved3D: savedPolicy)
            XCTAssertEqual(value, .runningUnverified)
            XCTAssertEqual(value.label, "Graphics mode unknown")
        }
    }

    func testOwnedRunningSessionReportsItsOwnRunNotTheSavedPolicy() {
        func label(_ run: HvfGraphics3DStatus) -> String? {
            HvfGraphicsRuntimePresentation.classify(running: true, ownedRun: run, saved3D: run == .standard).label
        }
        XCTAssertNil(label(.standard))
        XCTAssertEqual(label(.requested), "Experimental 3D requested")
        XCTAssertEqual(label(.d3d11Advertised), "Experimental 3D · Direct3D 11 forwarding offered to Windows")
        XCTAssertEqual(label(.vulkanOnly), "Experimental 3D · Only Vulkan offered to Windows")
    }

    func testStoppedExperimentalPolicyIsExplicitlyFuturePath() {
        let value = HvfGraphicsRuntimePresentation.classify(running: false, ownedRun: nil, saved3D: true)
        XCTAssertEqual(value, .nextLaunchExperimental)
        XCTAssertEqual(value.label, "Experimental 3D from the next start")
    }

    /// The dashboard said "Graphics mode unknown" for every Windows the app itself started: it
    /// asked a launch path the app no longer uses. The session's own run answers now.
    @MainActor
    func testTheSessionsOwnRunningProcessReportsItsGraphics() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(); defer { f.clean() }
        let session = f.base.session()
        XCTAssertNil(session.ownedRunGraphics, "no run of its own")
        session.process = f.process; session.ownedController = f.controller
        XCTAssertFalse(f.base.config.virtioGpu3d)
        XCTAssertEqual(session.ownedRunGraphics, .standard)
    }
}
