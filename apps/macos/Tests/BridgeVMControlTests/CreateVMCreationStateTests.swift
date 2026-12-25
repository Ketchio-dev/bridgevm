import XCTest
@testable import BridgeVMControl

final class CreateVMCreationStateTests: XCTestCase {
    func testUncertainPublicationRequiresExplicitReadbackInsteadOfAnotherCreation() {
        var state = CreateVMCreationState()
        var adoptions = 0
        let result = state.complete(.publishedButUnsynced(config, "retained, sync unconfirmed")) { _ in
            adoptions += 1; return true
        }
        XCTAssertFalse(result.dismiss)
        XCTAssertEqual(result.code, "vm-publication-unconfirmed")
        XCTAssertEqual(result.message, "retained, sync unconfirmed")
        XCTAssertEqual(adoptions, 0)
        XCTAssertFalse(state.permitsCreation)
        XCTAssertEqual(state.published, config)
        XCTAssertFalse(state.recover { _ in adoptions += 1; return false })
        let failure = state.recoveryFailureMessage
        XCTAssertTrue(failure.contains("retained, sync unconfirmed"))
        XCTAssertTrue(failure.contains("Load Saved VM"))
        XCTAssertEqual(state.recoveryFailureMessage, failure)
        XCTAssertFalse(state.permitsCreation)
        XCTAssertEqual(state.published, config)
        XCTAssertTrue(state.recover { saved in
            adoptions += 1; XCTAssertEqual(saved, config); return true
        })
        XCTAssertEqual(adoptions, 2)
        XCTAssertNil(state.published)
        XCTAssertTrue(state.publicationWarning.isEmpty)
    }

    func testConfirmedCreationRetainsConfigWhenReadbackFails() {
        var state = CreateVMCreationState()
        let result = state.complete(.created(config)) { _ in false }
        XCTAssertFalse(result.dismiss)
        XCTAssertEqual(result.code, "library-publication-failed")
        XCTAssertFalse(state.permitsCreation)
        XCTAssertEqual(state.published, config)
    }

    func testARefusedImportShowsItsSentenceAndAllowsRetry() {
        var state = CreateVMCreationState()
        let result = state.complete(.refused("이 디스크는 다른 디스크를 기반으로 하니 합친 뒤 다시 가져오세요.")) { _ in
            XCTFail("nothing was published"); return true
        }
        XCTAssertEqual(result.code, "hvf-import-invalid")
        XCTAssertEqual(result.message, "이 디스크는 다른 디스크를 기반으로 하니 합친 뒤 다시 가져오세요.")
        XCTAssertFalse(result.dismiss)
        XCTAssertTrue(state.permitsCreation)
    }

    func testUnpublishedFailureAllowsRetryAndSuccessfulAdoptionDismisses() {
        var state = CreateVMCreationState()
        XCTAssertEqual(state.complete(nil) { _ in XCTFail(); return true }.code, "vm-materialization-failed")
        XCTAssertTrue(state.permitsCreation)
        XCTAssertTrue(state.complete(.created(config)) { $0 == config }.dismiss)
        XCTAssertNil(state.published)
    }

    func testCLIUncertainOutcomeSaysTheFilesWerePreserved() throws {
        XCTAssertThrowsError(try NativeCLICreateWindows.requireCreated(.publishedButUnsynced(config, "not confirmed"))) { error in
            XCTAssertTrue(error.localizedDescription.contains("preserved"))
        }
    }

    private var config: VMConfig {
        VMConfig(id: "vm", name: "VM", displayName: "VM", backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: "/fixture/bundle", runnerPath: "", launchSpecPath: "",
            handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "", guestName: "vm",
            displayWidth: 1440, displayHeight: 900, installPending: true)
    }
}
