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

    func testItOffersStartTheAppsAndAppWindowsAsTheVirtualMachineMenuDoes() {
        var state = HvfVirtualMachineMenuState()
        state.sendsKeys = true
        state.windowsAppsUnavailable = nil
        state.appWindowsOn = true
        state.appWindowsAvailable = true
        XCTAssertEqual(HvfDockMenu.entries(state: state, apps: [calculator, notepad], appsStatus: "Loading…"), [
            .init(title: HvfDockMenu.startMenuTitle, action: .startMenu),
            .init(title: "Calculator", action: .startApp(calculator)),
            .init(title: "Notepad", action: .startApp(notepad)),
            .init(title: "Leave App Windows", action: .appWindows),
        ])
        XCTAssertEqual(HvfDockMenu.entries(state: state, apps: [], appsStatus: "Loading Windows apps…")[1],
                       .init(title: "Loading Windows apps…", action: nil), "no apps yet: what the list is doing")
        XCTAssertEqual(HvfDockMenu.entries(state: HvfVirtualMachineMenuState(), apps: [calculator], appsStatus: ""), [],
                       "a stopped VM: nothing")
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
