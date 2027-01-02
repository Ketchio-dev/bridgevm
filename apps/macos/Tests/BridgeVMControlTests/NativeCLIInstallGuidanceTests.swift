import XCTest
@testable import BridgeVMControl

final class NativeCLIInstallGuidanceTests: XCTestCase {
    func testActiveTerminalAndDonePhasesGiveDistinctNextActions() {
        let active = result(.installing), failed = result(.failed, failure: "synthetic")
        let cancelled = result(.cancelled), done = result(.done)
        XCTAssertTrue(active.text.contains("To follow progress, run `bridgevm app install-status 개발-vm`."))
        XCTAssertTrue(failed.text.contains("To try again, run `bridgevm app install 개발-vm`."))
        XCTAssertTrue(cancelled.text.contains("To try again, run `bridgevm app install 개발-vm`."))
        XCTAssertTrue(done.text.contains("Next: run `bridgevm app readiness 개발-vm`"))
        XCTAssertFalse(active.text.contains("Request: completed"))
    }

    func testInstallCommandsKeepTheLibraryWhenTwoVMsHaveTheSameID() {
        let active = result(.installing, library: "/library")
        XCTAssertTrue(active.text.contains("install-status 개발-vm --library '/library'"), active.text)
        XCTAssertTrue(active.text.contains("install-cancel 개발-vm --library '/library'"), active.text)
        XCTAssertTrue(result(.cancelled, library: "/library").text.contains("install 개발-vm --library '/library'"))
        XCTAssertTrue(result(.done, library: "/library").text.contains("readiness 개발-vm --library '/library'"))
    }

    func testBadDriversKeepTheBundledISOAvailableForNewVM() throws {
        let failure = try XCTUnwrap(HvfWindowsInstallSession.unusableDrivers(["BLOCKER[guest-payload-manifest]: missing"]))
        let text = result(.failed, failure: failure).text
        XCTAssertTrue(text.contains("New VM…"), text)
        XCTAssertTrue(text.contains("reuse"), text)
        XCTAssertFalse(text.contains("Delete this VM"), text)
        XCTAssertFalse(text.contains("To try again"), text)
    }

    func testInvalidSavedSizeDoesNotSuggestRetryOrDriverReplacement() {
        let text = result(.failed, failure: HvfWindowsInstallPlan.invalidDiskSize).text
        XCTAssertTrue(text.contains("New VM…"))
        XCTAssertFalse(text.contains("To try again") || text.contains("drivers"))
    }

    func testRestoringTheArmISOAllowsRetryWithoutDeletingTheVM() {
        let text = result(.failed, failure: HvfWindowsInstallSession.notArm64ISO).text
        XCTAssertTrue(text.contains("bridgevm app install 개발-vm"), text)
        XCTAssertFalse(text.contains("Delete this VM"), text)
    }

    /// Status and install text use plain step words; operation IDs, phase codes and the scope stay in JSON.
    func testTextUsesPlainStepsAndKeepsIDsInJSON() throws {
        let active = result(.installing), failed = result(.failed, failure: "Windows installation couldn’t start.")
        XCTAssertEqual(active.text, """
        Windows installation: 개발-vm
        Status: Installing Windows
        To follow progress, run `bridgevm app install-status 개발-vm`.
        To cancel, run `bridgevm app install-cancel 개발-vm`.

        """)
        XCTAssertTrue(failed.text.contains("Status: Failed\nWindows installation couldn’t start.\n"), failed.text)
        let operationID = try XCTUnwrap(active.observation?.operationID)
        for value in [active, failed] {
            XCTAssertFalse(value.text.contains(operationID), value.text)
            XCTAssertFalse(value.text.contains("app-owned-install"), value.text)
        }
        let json = String(decoding: try JSONEncoder().encode(active), as: UTF8.self)
        XCTAssertTrue(json.contains(operationID) && json.contains("\"installing\""), json)
        let accepted = NativeCLIInstallResult(command: "install", vmID: "vm", libraryPath: "/library",
            appInstanceID: nil, disposition: .accepted,
            observation: nil, unavailableReason: nil, complete: true)
        XCTAssertEqual(accepted.text, "Windows installation: vm\nInstallation started.\n")
    }

    func testAcceptedRequestThatFailedImmediatelyDoesNotClaimInstallationStarted() {
        func accepted(_ phase: NativeInstallObservation.Phase) -> String {
            NativeCLIInstallResult(command: "install", vmID: "vm", libraryPath: "/library", appInstanceID: nil,
                disposition: .accepted, observation: result(phase).observation, unavailableReason: nil,
                complete: phase != .failed).text
        }
        XCTAssertFalse(accepted(.failed).contains("Installation started."))
        XCTAssertTrue(accepted(.failed).contains("Status: Failed"))
        XCTAssertTrue(accepted(.installing).contains("Installation started.\nStatus: Installing Windows"))
    }

    func testTextGuidanceDoesNotChangeVersionedJSON() throws {
        let value = result(.done)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        XCTAssertEqual(object["schema"] as? String, "bridgevm.app-install-command.v2")
        XCTAssertEqual(object["scope"] as? String, "app-owned-install")
        XCTAssertEqual(object["complete"] as? Bool, true)
        XCTAssertEqual((object["observation"] as? [String: Any])?["phase"] as? String, "done")
        XCTAssertNil(object["nextAction"])
    }

    private func result(_ phase: NativeInstallObservation.Phase,
                        failure: String? = nil, library: String = VMLibrary.root.path) -> NativeCLIInstallResult {
        let observation = NativeInstallObservation(operationID: UUID().uuidString,
            phase: phase, sessionRunning: phase == .installing,
            canCancel: phase == .installing, logTail: [], failure: failure)
        return NativeCLIInstallResult(command: "installStatus", vmID: "개발-vm",
            libraryPath: library, appInstanceID: UUID().uuidString,
            disposition: .status, observation: observation,
            unavailableReason: nil, complete: true)
    }
}
