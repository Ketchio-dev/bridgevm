import XCTest
@testable import BridgeVMControl

final class HvfInputRouteDiagnosticTests: XCTestCase {
    func testRouterDiagnosticFollowsOwnershipTransitions() {
        var router = HvfSessionInputRouter()
        XCTAssertEqual(router.routeDiagnostic(attached: false), "unowned-disconnected-inactive")
        router.beginOwnedBoot(binding: ["disk"])
        XCTAssertEqual(router.routeDiagnostic(attached: false), "owned-disconnected-inactive")
        router.attachUnknown(binding: ["disk"])
        XCTAssertEqual(router.routeDiagnostic(attached: true), "unowned-disconnected-inactive-attached")
    }
}
