#if canImport(AppKit)
import AppKit
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfDockPauseTests: XCTestCase {
    private func choice(_ title: String, in menu: NSMenu) throws -> HvfMenuAction {
        let item = try XCTUnwrap(menu.item(withTitle: title))
        XCTAssertTrue(item.isEnabled)
        XCTAssertEqual(item.action, #selector(HvfMenuAction.run))
        return try XCTUnwrap(item.target as? HvfMenuAction)
    }

    func testResumePausedWindowsAndPauseSleepingLinuxWithoutSendingGuestInput() throws {
        let windows = try HvfRuntimeKeyboardDraftFixture()
        defer { windows.remove() }
        let linux = try HvfRuntimeKeyboardDraftFixture()
        defer { linux.remove() }
        let active = HvfDockMenu.appIsActive, activate = HvfDockMenu.activateApp
        defer { HvfDockMenu.appIsActive = active; HvfDockMenu.activateApp = activate }
        HvfDockMenu.appIsActive = { false }
        HvfDockMenu.activateApp = { XCTFail("VMM controls don't need guest focus") }
        try windows.withSession { win in
            try linux.withSession { guest in
                win.beginOwnedInputBoot()
                win.connectionState = .connected(host: "WIN")
                win.serviceStarted = true
                win.guestStartApps = true
                win.handle(.unknown("BVPAUSE paused"))
                guest.config.linuxGuest = true
                guest.beginOwnedInputBoot()
                guest.connectionState = .booting
                guest.handle(.unknown("BVSLEEP asleep"))
                let first = HvfDisplayWindowState(session: win), second = HvfDisplayWindowState(session: guest)
                let menu = try XCTUnwrap(HvfDockMenu.make(displays: [first, second]))
                XCTAssertEqual(menu.items.filter { $0.isEnabled && !$0.isSeparatorItem }.map(\.title), ["Resume", "Pause"])
                XCTAssertEqual(first.startApps.status, .idle)
                try choice("Resume", in: menu).run()
                XCTAssertEqual(try windows.bytes(windows.input), Data("RESUME\n".utf8))
                XCTAssertNil(try linux.bytes(linux.input))
                try choice("Pause", in: menu).run()
                XCTAssertEqual(try linux.bytes(linux.input), Data("PAUSE\n".utf8))
                XCTAssertTrue(guest.guestAsleep)
                XCTAssertEqual(try windows.commands(), [])
                XCTAssertEqual(try linux.commands(), [])
                XCTAssertNil(HvfDockMenu.make(displays: [first]), "waiting for the Resume acknowledgement")
            }
        }
    }

    func testStaleDockActionsDoNotToggleTheOppositeStateOrANewBoot() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        let active = HvfDockMenu.appIsActive
        defer { HvfDockMenu.appIsActive = active }
        HvfDockMenu.appIsActive = { true }
        try fixture.withSession { session in
            session.beginOwnedInputBoot()
            session.connectionState = .booting
            let display = HvfDisplayWindowState(session: session)
            let pause = try choice("Pause", in: XCTUnwrap(HvfDockMenu.make(displays: [display])))
            session.handle(.unknown("BVPAUSE paused"))
            pause.run()
            let resume = try choice("Resume", in: XCTUnwrap(HvfDockMenu.make(displays: [display])))
            session.handle(.unknown("BVPAUSE resumed paused_ms=10"))
            resume.run()
            session.vmmListening = false
            pause.run()
            session.vmmListening = true
            session.handle(.unknown("PSCI SYSTEM_RESET: reboot 1/3"))
            XCTAssertTrue(session.pauseToggleAvailable)
            pause.run()
            session.handle(.unknown("BVPAUSE paused"))
            resume.run()
            XCTAssertNil(try fixture.bytes(fixture.input))
            try choice("Resume", in: XCTUnwrap(HvfDockMenu.make(displays: [display]))).run()
            XCTAssertEqual(try fixture.bytes(fixture.input), Data("RESUME\n".utf8))
        }
    }
}
#endif
