import XCTest
@testable import BridgeVMControl

@MainActor
final class LibrarySidebarTests: XCTestCase {
    /// VoiceOver reads the Virtual machines button's count badge with its unit, not as a bare number.
    func testVMCountValueNamesItsUnit() {
        XCTAssertEqual(LibrarySidebar.vmCountText(0), "0 VMs")
        XCTAssertEqual(LibrarySidebar.vmCountText(1), "1 VM")
        XCTAssertEqual(LibrarySidebar.vmCountText(3), "3 VMs")
    }

    /// The toolbar had an All VMs button that showed the overview already on screen (or, in a narrow window, the
    /// list its own back button shows), so pressing it changed nothing. New VM stays.
    func testToolbarHasNoAllVMsButton() throws {
        let fixture = try LibraryDashboardNavigationFixture()
        defer { fixture.clean() }
        var body = ""
        dump(LibrarySidebar(library: fixture.library).body, to: &body)
        XCTAssertTrue(body.contains("bridgevm.library.toolbar.create"), "the walk reaches the toolbar")
        XCTAssertTrue(body.contains("New VM"), "the walk reaches the toolbar's labels")
        XCTAssertFalse(body.contains("All VMs"))
        XCTAssertFalse(body.contains("square.grid.2x2"))
    }
}
