#if canImport(AppKit)
import Foundation
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// The menu bar's Virtual Machine menu replaces the Guest windows button that sat over the top-right corner
/// of the Windows display, where a maximized Windows app has its close button.
@MainActor
final class HvfVirtualMachineMenuTests: XCTestCase {
    private typealias Owned = HvfOwnedRuntimeControllerTests.Fixture

    func testNativeMenuShowsEnglishActionsAndTheStoppedGuestExplanation() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Native SwiftUI menu hosting requires macOS 14.4") }
        let menu = NSHostingMenu(rootView: HvfVirtualMachineMenuContent())
        menu.update()
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), [
            "Settings…", "Save Screenshot…", "Copy Files to VM…", "Copy File from Windows…", "Send Ctrl+Alt+Delete", "Send Key", "Send Text…", "Open Snipping Tool", "Mute Sound", "Pause", "Suspend", "Take Snapshot", "Restart", "Shut Down",
            "Insert Disc Image…", "Eject Disc Image",
            "Windows Apps", "Show Open Windows", "Enter App Windows"
        ])
        XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "Save Screenshot…")).isEnabled)
        XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "Take Snapshot")).isEnabled)
        XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "Copy Files to VM…")).isEnabled)
        XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "Send Text…")).isEnabled)
        XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "Mute Sound")).isEnabled)
        XCTAssertFalse(try XCTUnwrap(menu.item(withTitle: "Copy File from Windows…")).isEnabled)
        let settings = try XCTUnwrap(menu.items.first)
        XCTAssertEqual(settings.keyEquivalent, ",")
        XCTAssertEqual(settings.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask), .command)
        let appWindows = try XCTUnwrap(menu.items.last)
        XCTAssertEqual(appWindows.keyEquivalent, "c")
        XCTAssertEqual(appWindows.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask), [.control, .command])
        let apps = try XCTUnwrap(menu.items.first { $0.title == "Windows Apps" }?.submenu)
        apps.update()
        XCTAssertEqual(apps.items.map(\.title), ["Start the VM to see its Windows apps."])
        XCTAssertFalse(try XCTUnwrap(apps.items.first).isEnabled)
    }

    /// The library's menus had Pause and Suspend for a running VM, but not Restart. Without Guest Tools it asks
    /// before a Reset, and Cancel sends nothing.
    func testTheLibraryRestartsARunningVMAndCancelSendsNothing() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Native SwiftUI menu hosting requires macOS 14.4") }
        let f = try Owned(); defer { f.clean() }
        let session = bind(f)
        func titles() -> [String] {
            let menu = NSHostingMenu(rootView: HvfRestartMenuItem(session: session))
            menu.update()
            return menu.items.map(\.title)
        }
        XCTAssertFalse(titles().contains("Restart"), "not running yet")
        f.controller.receive(.ready)
        session.beginOwnedInputBoot()
        session.connectionState = .booting
        XCTAssertEqual(titles(), ["Restart"])
        var asked: [String] = []
        session.restartFromMenu(tell: { XCTFail($0 ?? "") }) { alert, then in
            asked.append(alert.messageText)
            then(.alertFirstButtonReturn)
        }
        XCTAssertEqual(asked, ["Reset this VM?"])
        XCTAssertNil(session.resetConfirmation)
        XCTAssertNil(session.restartRequest)
    }

    /// Only the framebuffer, the notices and the paused overlay are over Windows; the Guest windows
    /// sheet hangs off the display, opened from the menu.
    func testTheDisplayHasNoButtonOverWindows() {
        let root = URL(fileURLWithPath: "/tmp/bridgevm-menu-" + UUID().uuidString)
        let session = HvfEngineSession(config: config(root), repoRoot: root) { _ in false }
        let body = String(reflecting: type(of: HvfLiveDisplaySurface(session: session).body))
        XCTAssertTrue(body.contains("HvfFramebufferView"), body)
        XCTAssertFalse(body.contains("Button"), body)
        XCTAssertTrue(body.contains("HvfWindowInventoryPanel"), body)
    }

    func testPauseWaitsForResumeButRestartStaysAvailable() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        defer { session.closeLiveInput() }
        f.controller.receive(.ready)
        session.beginOwnedInputBoot()
        session.connectionState = .booting
        let display = HvfDisplayWindowState(session: session)
        display.perform(.pause)
        let pausing = HvfVirtualMachineMenuState(session: session)
        XCTAssertTrue(pausing.pauses && pausing.paused, "Resume while pausing")
        display.perform(.pause)
        let resuming = HvfVirtualMachineMenuState(session: session)
        XCTAssertFalse(resuming.pauses)
        XCTAssertTrue(resuming.restarts)
        display.perform(.pause) // stale menu item
        let input = URL(fileURLWithPath: session.config.evidenceDir).appendingPathComponent("input.ctl")
        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "PAUSE\nRESUME\n")
        session.handle(.unknown("BVPAUSE resumed ms=20"))
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).pauses)
    }

    func testItemsFollowTheSessionInFront() throws {
        let off = HvfVirtualMachineMenuState(session: nil)
        XCTAssertEqual(off, HvfVirtualMachineMenuState(sendsKeys: false, pauses: false, paused: false,
                                                       restarts: false, stops: false, listsWindows: false))
        let root = URL(fileURLWithPath: "/tmp/bridgevm-menu-" + UUID().uuidString)
        XCTAssertEqual(HvfVirtualMachineMenuState(session: HvfEngineSession(config: config(root), repoRoot: root) { _ in false }),
                       off, "a stopped VM's window")

        let f = try Owned(); defer { f.clean() }
        let session = bind(f)
        f.controller.receive(.ready)
        session.beginOwnedInputBoot()
        session.connectionState = .booting
        var state = HvfVirtualMachineMenuState(session: session)
        XCTAssertTrue(state.sendsKeys && state.pauses && state.restarts && state.stops)
        session.config.rollback = true
        if #available(macOS 14.4, *) {
            let menu = NSHostingMenu(rootView: HvfVirtualMachineMenuItems(
                state: HvfVirtualMachineMenuState(session: session), startApps: nil, perform: { _ in }))
            menu.update()
            XCTAssertNotNil(menu.item(withTitle: "Shut Down and Discard Changes"))
        }
        let notice = HvfGuestStopWait.windowsClosingApps.message(linux: false, discardChanges: true)
        XCTAssertTrue(notice.contains("including saved files"))
        XCTAssertFalse(notice.contains("Save any open work"))
        XCTAssertTrue(HvfGuestStopWait.windowsStillRunning.message(linux: true, discardChanges: true).contains("without asking"))
        session.config.rollback = false
        XCTAssertFalse(state.paused)
        XCTAssertFalse(state.listsWindows, "no agent yet to list windows")

        session.connectionState = .connected(host: "BRIDGEVM")
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).listsWindows)

        session.pause = .paused
        state = HvfVirtualMachineMenuState(session: session)
        XCTAssertTrue(state.pauses && state.paused, "Resume")
        XCTAssertFalse(state.sendsKeys || state.listsWindows, "a paused guest takes no input")
        session.pause = .running

        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        state = HvfVirtualMachineMenuState(session: session)
        XCTAssertFalse(state.stops, "the stop is under way")
    }

    /// The Dock icon's menu (HvfDockMenu) for a running VM: its first item opens Windows' Start menu; a stopped VM's
    /// window adds nothing.
    func testTheDockMenuOpensStartForARunningVM() throws {
        let root = URL(fileURLWithPath: "/tmp/bridgevm-menu-" + UUID().uuidString)
        XCTAssertNil(HvfDockMenu.make(displays: [HvfDisplayWindowState(session:
            HvfEngineSession(config: config(root), repoRoot: root) { _ in false })]), "a stopped VM: no menu")

        let f = try Owned(); defer { f.clean() }
        let session = bind(f)
        f.controller.receive(.ready)
        session.beginOwnedInputBoot()
        session.connectionState = .connected(host: "BRIDGEVM")
        let display = HvfDisplayWindowState(session: session)
        let menu = try XCTUnwrap(HvfDockMenu.make(displays: [display]))
        let start = try XCTUnwrap(menu.items.first)
        XCTAssertEqual(start.title, HvfDockMenu.startMenuTitle)
        XCTAssertTrue(start.isEnabled)
        let input = URL(fileURLWithPath: f.base.config.evidenceDir).appendingPathComponent("input.ctl")
        // The owned launch pins this run's channel. Do not unlink it between launch and the first key.
        XCTAssertEqual(try Data(contentsOf: input), Data())
        let isActive = HvfDockMenu.appIsActive, activate = HvfDockMenu.activateApp
        defer { HvfDockMenu.appIsActive = isActive; HvfDockMenu.activateApp = activate }
        var activations = 0
        HvfDockMenu.appIsActive = { false } // another Mac app is in front: Start would open behind it
        HvfDockMenu.activateApp = { activations += 1 }
        _ = (start.target as? NSObject)?.perform(try XCTUnwrap(start.action))
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(try Data(contentsOf: input), Data(), "after BridgeVM came forward")
        for _ in 0..<50 where try Data(contentsOf: input).isEmpty { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "KEY win\n")
    }

    /// Once a Shut Down waits for Windows the menu's Shut Down is off, so the display itself shows the wait with the
    /// library's Shut Down Again and Force Stop; a full-screen VM window had no sign of it and no way out.
    func testTheDisplayShowsAStopWaitingForWindowsWithItsWayOut() async throws {
        let f = try Owned(); defer { f.clean() }
        let session = bind(f)
        f.controller.receive(.ready)
        // The strip's close button is .plain, so the probe sees only Force Stop and Shut Down Again.
        let buttons = InstallCancellationButtonProbe()
        let host = NSHostingView(rootView: HvfLiveDisplaySurface(session: session)
            .buttonStyle(InstallCancellationProbeStyle(probe: buttons)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        func roles() async -> [ButtonRole?] {
            for _ in 0..<5 { await Task.yield() }
            host.layoutSubtreeIfNeeded()
            return buttons.entries.values.map(\.role)
        }
        let none = await roles()
        XCTAssertEqual(none, [], "no stop yet")

        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        let waiting = await roles()
        XCTAssertEqual(waiting, [.destructive], "Force Stop while Windows closes its apps")

        f.clock.value = 290; f.controller.tick()
        XCTAssertEqual(session.stopWait, .windowsStillRunning)
        let stillRunning = await roles()
        XCTAssertEqual(stillRunning.count, 2, "Shut Down Again and Force Stop")
        try XCTUnwrap(buttons.entries.values.first { $0.role == nil }).activateIfEnabled()
        XCTAssertEqual(session.stopWait, .windowsClosingApps, "the window's Shut Down Again asked Windows again")
    }

    func testTheMenuActsOnTheMainVMWindow() {
        let root = URL(fileURLWithPath: "/tmp/bridgevm-menu-" + UUID().uuidString)
        let target = HvfVirtualMachineMenuTarget()
        let a = HvfDisplayWindowState(session: HvfEngineSession(config: config(root), repoRoot: root) { _ in false })
        let b = HvfDisplayWindowState(session: HvfEngineSession(config: config(root), repoRoot: root) { _ in false })
        target.became(a)
        target.resigned(b)
        XCTAssertTrue(target.display === a)
        target.became(b)
        target.resigned(a)
        XCTAssertTrue(target.display === b)
        target.resigned(b)
        XCTAssertNil(target.display, "the library window is in front")

        a.perform(.windows)
        XCTAssertEqual(a.sheet, .windows, "Show Open Windows opens the window's sheet")
        XCTAssertNil(b.sheet)
    }

    /// Open Snipping Tool sends Windows+Shift+S, the capture bar's own chord, in both Command key
    /// settings: a Mac keyboard has no PrtSc key and ⌘⇧S is Ctrl+Shift+S in the default one.
    func testScreenCaptureSendsWindowsShiftSInBothCommandKeyModes() throws {
        for mode in [HvfCommandKeyMode.mac, .windows] {
            let root = URL(fileURLWithPath: "/tmp/bridgevm-menu-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            var config = config(root)
            config.commandKeyMode = mode
            HvfDisplayWindowState(session: HvfEngineSession(config: config, repoRoot: root) { _ in false }).perform(.screenCapture)
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("input.ctl"), encoding: .utf8),
                           "KEY win+shift+s\n", mode.rawValue)
        }
    }

    func testSendTextOpensThisWindowsDraftWithoutSendingIt() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Requires NSHostingMenu") }
        _ = NSApplication.shared
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        defer { session.closeLiveInput() }
        f.controller.receive(.ready)
        session.beginOwnedInputBoot()
        session.connectionState = .booting
        let display = HvfDisplayWindowState(session: session)
        session.keyboardDraft.text = "Line 1\n서울 🖋"
        func menu() -> NSMenu {
            let menu = NSHostingMenu(rootView: HvfVirtualMachineMenuItems(
                state: HvfVirtualMachineMenuState(session: session), startApps: nil, perform: display.perform))
            menu.update()
            return menu
        }
        let windows = menu()
        let item = try XCTUnwrap(windows.item(withTitle: "Send Text…"))
        XCTAssertTrue(item.isEnabled)
        windows.performActionForItem(at: windows.index(of: item))
        XCTAssertEqual(display.sheet, .sendText)
        XCTAssertEqual(session.keyboardDraft.text, "Line 1\n서울 🖋")
        XCTAssertEqual(try String(contentsOfFile: session.config.evidenceDir + "/input.ctl", encoding: .utf8), "")
        display.sheet = nil
        session.pause = .paused
        XCTAssertFalse(try XCTUnwrap(menu().item(withTitle: "Send Text…")).isEnabled)
        display.perform(.sendText)
        XCTAssertNil(display.sheet)
        session.config.linuxGuest = true
        XCTAssertNil(menu().item(withTitle: "Send Text…"))
    }

    func testSendKeyMenuReachesTheGuestKeyboardWithoutHostShortcuts() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Requires NSHostingMenu") }
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        defer { session.closeLiveInput() }
        f.controller.receive(.ready)
        session.beginOwnedInputBoot()
        session.connectionState = .booting
        let display = HvfDisplayWindowState(session: session)
        // AppKit dispatches menu actions through NSApp, also when this test runs by itself.
        _ = NSApplication.shared
        func keys() throws -> NSMenu {
            let menu = NSHostingMenu(rootView: HvfVirtualMachineMenuItems(
                state: HvfVirtualMachineMenuState(session: session), startApps: nil, perform: display.perform))
            menu.update()
            let keys = try XCTUnwrap(menu.item(withTitle: "Send Key")?.submenu)
            keys.update()
            return keys
        }
        let windows = try keys()
        XCTAssertNotNil(windows.item(withTitle: "Windows Key"))
        for title in ["Ctrl+Shift+Esc — Task Manager", "Print Screen", "Page Down"] {
            let item = try XCTUnwrap(windows.item(withTitle: title))
            windows.performActionForItem(at: windows.index(of: item))
        }
        let functions = try XCTUnwrap(windows.item(withTitle: "Function Keys")?.submenu)
        functions.update()
        XCTAssertEqual(functions.items.map(\.title), (1...12).map { "F\($0)" })
        functions.performActionForItem(at: 11)
        session.config.linuxGuest = true
        let linux = try keys()
        XCTAssertNotNil(linux.item(withTitle: "Super"))
        XCTAssertNil(linux.item(withTitle: "Ctrl+Shift+Esc — Task Manager"))
        session.guestAsleep = true
        display.perform(.sendKey("delete"))
        session.guestAsleep = false
        session.pause = .paused
        display.perform(.sendKey("enter"))
        let path = session.config.evidenceDir + "/input.ctl"
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "KEY ctrl+shift+esc\nKEY printscreen\nKEY pagedown\nKEY f12\n")
    }

    private func config(_ root: URL) -> HvfEngineConfig {
        HvfEngineConfig(targetDiskPath: root.appendingPathComponent("disk").path,
            uefiVarsPath: root.appendingPathComponent("vars").path, evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("agent.ctl").path)
    }

    private func bind(_ f: Owned) -> HvfEngineSession {
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root,
            processIsRunning: { _ in false }, vtpmKeyProvider: f.base.keys)
        session.process = f.process
        session.ownedProcessIdentity = f.controller.identity
        session.ownedController = f.controller
        session.ownedStartNow = { f.clock.value }
        let token = f.controller.identity.token
        f.controller.onChange = { [weak session] in session?.ownedRuntimeChanged(token: token) }
        try? FileManager.default.createDirectory(atPath: f.base.config.evidenceDir, withIntermediateDirectories: true)
        return session
    }
}
#endif
