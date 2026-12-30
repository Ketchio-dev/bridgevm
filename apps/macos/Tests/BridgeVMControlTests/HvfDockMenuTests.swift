#if canImport(AppKit)
import AppKit
import Foundation
import XCTest
@testable import BridgeVMControl

/// The Dock icon's menu (HvfDockMenu): Windows' Start menu, its apps and App Windows, where a Mac user looks for them
/// while App Windows hides the VM window.
@MainActor
final class HvfDockMenuTests: XCTestCase {
    private let calculator = HvfGuestStartApp(name: "Calculator", appID: "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App")
    private let notepad = HvfGuestStartApp(name: "Notepad", appID: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App")

    func testPinnedVMsOfferTheirCurrentDashboardActionWithoutStartingOnAStaleClick() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let suite = "dock-vms-" + UUID().uuidString
        let library = f.library()
        library.pinDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { library.pinDefaults.removePersistentDomain(forName: suite) }
        let vm = f.config("work")
        var other = f.config("lab"), pending = f.config("setup")
        other.name = vm.name
        other.bootMode = HvfLinuxGuest.bootMode
        pending.installPending = true
        library.vms = [vm, other, pending, f.config("unlisted")]
        for pin in [vm, other, pending] { library.setPinned(true, for: pin) }
        let state = HvfSuspend.stateURL(bundlePath: other.bundlePath)
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: state)
        let active = HvfDockMenu.appIsActive
        defer { HvfDockMenu.appIsActive = active }
        HvfDockMenu.appIsActive = { true }
        let menu = try XCTUnwrap(HvfDockMenu.make(displays: [], library: library))
        XCTAssertEqual(menu.items.map(\.title), ["Start work (work)", "Resume work (lab)"])
        XCTAssertTrue(f.runtimeConfigs.isEmpty)
        XCTAssertTrue(library.cachedControlModels.isEmpty)
        library.setPinned(false, for: other)
        try XCTUnwrap(menu.items.last?.target as? HvfMenuAction).run()
        let session = try XCTUnwrap(library.hvfRuntimeSession(for: vm))
        session.connectionState = .booting
        try XCTUnwrap(menu.items.first?.target as? HvfMenuAction).run()
        let running = try XCTUnwrap(HvfDockMenu.make(displays: [], library: library))
        XCTAssertEqual(running.items.map(\.title), ["Open Display for work (work)"])
        session.connectionState = .stopped
        try XCTUnwrap(running.items.first?.target as? HvfMenuAction).run()
        XCTAssertTrue(library.cachedControlModels.isEmpty)
        XCTAssertEqual(session.connectionState, .stopped)
    }

    func testOnlyMatchingDockHeadersIncludeTheLibraryID() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        @MainActor func display(_ id: String, _ title: String) throws -> HvfDisplayWindowState {
            var vm = fixture.config(id)
            vm.name = title
            vm.displayName = title
            let config = try XCTUnwrap(HvfEngineConfig.libraryVM(vm, rootURL: fixture.root))
            let session = HvfEngineSession(config: config, repoRoot: fixture.root) { _ in false }
            session.beginOwnedInputBoot()
            session.connectionState = .connected(host: "WIN")
            return HvfDisplayWindowState(session: session)
        }
        let work = try display("work", "Windows"), lab = try display("lab", "Windows")
        let other = try display("test", "Preview")
        let menu = try XCTUnwrap(HvfDockMenu.make(displays: [work, lab, other]))
        let items = menu.items.filter { !$0.isSeparatorItem }
        XCTAssertEqual(items.filter { !$0.isEnabled }.map(\.title), ["Windows (work)", "Windows (lab)", "Preview"])
        XCTAssertEqual(items.filter { $0.isEnabled }.map(\.title),
                       [HvfDockMenu.startMenuTitle, "Pause", HvfDockMenu.startMenuTitle, "Pause", HvfDockMenu.startMenuTitle, "Pause"])
        XCTAssertEqual(menu.items.filter(\.isSeparatorItem).count, 2)
        XCTAssertEqual(work.session.displayTitle, "Windows")
    }

    func testItOffersStartTheAppsAndAppWindowsAsTheVirtualMachineMenuDoes() {
        var state = HvfVirtualMachineMenuState()
        state.sendsKeys = true
        state.windowsAppsUnavailable = nil
        state.appWindowsOn = true
        state.appWindowsAvailable = true
        state.pauses = true
        XCTAssertEqual(HvfDockMenu.entries(state: state, apps: [calculator, notepad], appsStatus: "Loading…"), [
            .init(title: HvfDockMenu.startMenuTitle, action: .startMenu),
            .init(title: "Calculator", action: .startApp(calculator)),
            .init(title: "Notepad", action: .startApp(notepad)),
            .init(title: "All Apps…", action: .allApps),
            .init(title: "Leave App Windows", action: .appWindows),
            .init(title: "Show Windows Taskbar", action: .taskbar),
            .init(title: "Pause", action: .pause(resume: false)),
        ])
        state.pauses = false
        state.taskbarShown = true
        XCTAssertEqual(HvfDockMenu.entries(state: state, apps: [], appsStatus: "").last,
                       .init(title: "Hide Windows Taskbar", action: .taskbar))
        state.appWindowsOn = false
        XCTAssertFalse(HvfDockMenu.entries(state: state, apps: [], appsStatus: "").contains { $0.action == .taskbar },
                       "the VM window shows the taskbar anyway")
        XCTAssertEqual(HvfDockMenu.entries(state: state, apps: [], appsStatus: "Loading Windows apps…")[1],
                       .init(title: "Loading Windows apps…", action: nil), "no apps yet: what the list is doing")
        XCTAssertEqual(HvfDockMenu.entries(state: HvfVirtualMachineMenuState(), apps: [calculator], appsStatus: ""), [],
                       "a stopped VM: nothing")
    }

    /// A Dock menu cannot fill in once open, so the apps are asked for when App Windows hides the VM window: the first
    /// Dock menu lists them (the interrogation of #1424: it showed "Loading…" until the menu bar was opened once).
    func testEnteringAppWindowsAsksForTheAppsTheDockMenuLists() throws {
        let root = URL(fileURLWithPath: "/tmp/bridgevm-dock-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = HvfEngineConfig(targetDiskPath: root.appendingPathComponent("disk").path,
            uefiVarsPath: root.appendingPathComponent("vars").path, evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("agent.ctl").path)
        let session = HvfEngineSession(config: config, repoRoot: root) { _ in false }
        session.handle(.ready(host: "WIN v3-share2 putdata bigfile startapps agent=0123456789abcdef", tMs: 1))
        session.serviceStarted = true
        let display = HvfDisplayWindowState(session: session)
        display.hideForAppWindows()
        let sent = (try? String(contentsOf: root.appendingPathComponent("agent.ctl"), encoding: .utf8)) ?? ""
        XCTAssertEqual(sent.split(separator: "\n").filter { $0.hasPrefix("STARTAPPS ") }.count, 1, sent)
        XCTAssertEqual(display.startApps.status, .loading)
        let menu = try XCTUnwrap(HvfDockMenu.make(displays: [display]))
        let all = try XCTUnwrap(menu.item(withTitle: "All Apps…")?.target as? HvfMenuAction)
        let active = HvfDockMenu.appIsActive
        defer { HvfDockMenu.appIsActive = active }
        HvfDockMenu.appIsActive = { true }
        all.run()
        XCTAssertEqual(display.sheet, .allApps, "the full list opens even before the guest answers")
    }

    /// Start Menu presses the Windows key alone, which opens Start.
    func testStartMenuSendsTheWindowsKey() throws {
        let root = URL(fileURLWithPath: "/tmp/bridgevm-dock-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = HvfEngineConfig(targetDiskPath: root.appendingPathComponent("disk").path,
            uefiVarsPath: root.appendingPathComponent("vars").path, evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("agent.ctl").path)
        let display = HvfDisplayWindowState(session: HvfEngineSession(config: config, repoRoot: root) { _ in false })
        HvfDockMenu.perform(.startMenu, display: display)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("input.ctl"), encoding: .utf8), "KEY win\n")
    }
}
#endif
