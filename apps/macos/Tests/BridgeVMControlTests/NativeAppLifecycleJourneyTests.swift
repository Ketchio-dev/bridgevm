import XCTest
@testable import BridgeVMControl

@MainActor
final class NativeAppLifecycleJourneyTests: XCTestCase {
    func testAPendingInstallIsNotStartedAndAnInstalledVMIs() throws {
        let fixture = try HvfRuntimeWorkAdmissionFixture()
        defer { fixture.clean() }
        let pending = fixture.config(pending: true)
        fixture.save(pending); fixture.saveRequest(pending)
        let model = fixture.library()
        let pendingReadiness = try NativeCLIReadiness.snapshot(rootURL: fixture.root,
            id: pending.slug, repoRoot: fixture.runtimeRepo)
        XCTAssertFalse(pendingReadiness.engineChecksPerformed)
        XCTAssertEqual(pendingReadiness.launchBlockers.map(\.code), ["installation-pending"])
        guard case .refused = model.requestCLIStart(vmID: pending.slug) else { return XCTFail("pending install started") }

        var installed = pending; installed.installPending = false
        fixture.save(installed); model.reload()
        XCTAssertFalse(try NativeCLIReadiness.snapshot(rootURL: fixture.root,
            id: installed.slug, repoRoot: fixture.runtimeRepo).launchBlockers
            .contains { $0.code == "installation-pending" })
        XCTAssertThrowsError(try model.requestOwnedInstall(vmID: pending.slug, .installStatus)) {
            XCTAssertEqual($0 as? NativeInstallRefusal, .targetUnavailable)
        }

        guard case let .accepted(ticket, _) = model.requestCLIStart(vmID: installed.slug) else {
            return XCTFail("installed registration was not admitted")
        }
        ticket.invalidate("test ends before any start effect")
        XCTAssertEqual(fixture.runtimeCreations, 1)
    }
}
