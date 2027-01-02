import Foundation
import XCTest
@testable import BridgeVMControl

final class NativeCLIStopTests: XCTestCase {
    private typealias Fixture = NativeRuntimeControlTestSupport

    func testStopOptionsAndAbsentOwnerNeverCreateLibrary() throws {
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: ["stop", "개발-vm", "--json"]).command, .stop("개발-vm", force: false))
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: ["stop", "vm", "--force"]).command, .stop("vm", force: true))
        XCTAssertTrue(try NativeCLIOptions.parse(arguments: ["stop", "--help"]).showHelp)
        for args in [["stop"], ["stop", "../vm"], ["stop", "vm", "extra"], ["stop", "vm", "--timeout", "0"], ["start", "vm", "--force"], ["start", "stop", "--force"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args))
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("stop-absent-\(UUID().uuidString)")
        let result = NativeCLIRuntimeStop.run(rootURL: root, id: "vm")
        XCTAssertFalse(result.complete)
        XCTAssertEqual(result.unavailableReason, "ownerUnavailable")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testWaitAgainDoesNotSuggestStoppingTheDefaultLibraryVM() {
        let result = NativeCLIRuntimeStop(vmID: "vm", libraryPath: "/Volumes/Dev Lab/VMs", target: Fixture.target,
            operationID: Fixture.operationID, complete: false, observation: Fixture.observation(.guestGrace, exit: true),
            unavailableReason: NativeCLIRuntimeStop.stillShuttingDown)
        XCTAssertTrue(result.text.contains("stop vm --library '/Volumes/Dev Lab/VMs'"), result.text)
    }

    func testALostRunIsCheckedInTheSelectedLibrary() {
        let result = NativeCLIRuntimeStop(vmID: "vm", libraryPath: "/Volumes/Dev Lab/VMs", target: Fixture.target,
            operationID: nil, complete: false, observation: nil, unavailableReason: NativeRuntimeStopRefused.notOwned.reason)
        XCTAssertEqual(result.text, "Couldn’t confirm that vm stopped.\n"
            + "The app no longer owns this run; check `bridgevm app status vm --library '/Volumes/Dev Lab/VMs'`.\n")
    }

    /// Text names the result in plain words; the run token, PID, operation and scope stay in JSON.
    /// Every stop failure the app reports, its own missed deadline included, ends unconfirmed.
    func testStopTextIsPlainAndEveryUnconfirmedStopPointsToForceStop() throws {
        func stop(_ phase: NativeRuntimeStopObservation.Phase, _ reason: String?) -> NativeCLIRuntimeStop {
            NativeCLIRuntimeStop(vmID: "vm", libraryPath: VMLibrary.root.path, target: Fixture.target, operationID: Fixture.operationID,
                complete: reason == nil, observation: Fixture.observation(phase, exit: true),
                unavailableReason: reason)
        }
        let stopped = stop(.completed, nil)
        XCTAssertEqual(stopped.text, "Stopped vm.\n")
        let json = String(decoding: try JSONEncoder().encode(stopped), as: UTF8.self)
        for value in [Fixture.token, Fixture.operationID, "app-owned-runtime-control", "\"processID\":123"] {
            XCTAssertTrue(json.contains(value), value)
        }
        for failure in ["cleanupFailed", "runnerExitedWithoutComplete", "deadlineExceeded"] {
            XCTAssertEqual(stop(.unconfirmed, failure).text, """
            Couldn’t confirm that vm stopped.
            Check the VM in BridgeVM, and choose Force Stop if it’s still running.

            """, failure)
        }
        XCTAssertEqual([stopped, stop(.unconfirmed, "cleanupFailed"), stop(.guestGrace, "stillShuttingDown")].map(\.exitStatus), [0, 1, 3])
        XCTAssertEqual(stop(.guestGrace, "stillShuttingDown").text, """
        vm is still running. Let updates finish. If the screen is locked, sign in; if an app blocks shutdown, save your work before closing it.
        If Discard changes at shutdown is on, copy important files outside the VM first.
        Run `bridgevm app stop vm` to wait again. This may request shutdown again.
        `--force` can lose unsaved work and interrupt updates. It waits up to a minute for confirmation.

        """)
    }
}
