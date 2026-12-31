import Foundation
import XCTest
@testable import BridgeVMControl

/// Virtual Machine > Windows Apps: the agent's STARTAPPS rows are guest bytes, parsed row by row; STARTAPP goes only to an
/// agent whose READY carries `startapps`, with an AppID the agent takes.
final class HvfGuestStartAppsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1000)
    private let calculator = "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App"
    private let notepad = "{6D809377-6AF0-444B-8957-A3773F02200E}\\Notepad++\\notepad++.exe"

    private func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
    private func row(_ name: String, _ id: String) -> String { b64(name) + "|" + b64(id) }

    func testRowsAreStrictBase64UTF8WithAnAppIDTheAgentTakes() {
        XCTAssertEqual(HvfGuestStartApp(row: row("Calculator", calculator)), HvfGuestStartApp(name: "Calculator", appID: calculator))
        XCTAssertEqual(HvfGuestStartApp(row: row(" Note\u{7}pad++\u{202E}\u{2028} ", notepad))?.name, "Notepad++",
                       "control, format and separator characters never reach a menu item")
        let malformed = [
            "", "|", b64("Calculator"), row("Calculator", calculator) + "|" + b64("x"), "QQ|" + b64(calculator),
            "Q Q==|" + b64(calculator), b64("Calculator") + "|" + Data([0x41, 0xC3, 0x28]).base64EncodedString(),
            row("", calculator), row(" \u{7} ", calculator), row(String(repeating: "n", count: 257), calculator),
            row("Calculator", "x\" & calc & \""), row("Calculator", "..\\cmd.exe"), row("Calculator", "C:\\Windows\\cmd.exe"),
            row("Calculator", ""), row(String(repeating: "n", count: 200), String(repeating: "a", count: 6000)),
        ]
        for line in malformed { XCTAssertNil(HvfGuestStartApp(row: line), line) }
    }

    /// The agent's Test-BvStartAppId, the same cases as tests/integration/agent-start-apps-contract.ps1.
    func testAppIDRuleMatchesTheAgentsAndTheLaunchIsOneProtocolLine() throws {
        let guid = "{6D809377-6AF0-444B-8957-A3773F02200E}"
        for id in [calculator, notepad, "\(guid)\\Mozilla Firefox\\firefox.exe", "{7C5A40EF-A0FB-4BFC-874A-C0F2E0B9FA8E}\\Steam (x86)\\steam.exe",
                   "windows.immersivecontrolpanel_cw5n1h2txyewy!microsoft.windows.immersivecontrolpanel", "Microsoft.Windows.Explorer",
                   "MSEdge", "\(guid)\\카카오\\App~1 [beta] #2 @home.exe", String(repeating: "a", count: 1024)] {
            XCTAssertTrue(HvfGuestStartApps.isAppID(id), id)
            let command = try XCTUnwrap(HvfGuestStartApps.launchCommand(id))
            XCTAssertEqual(command, "STARTAPP " + b64(id))
            XCTAssertEqual(try HvfGuestCommand.normalize(command).get(), command)
        }
        for id in ["", " ", "x\"", "x'", "x`y", "x\ty", "x\ny", "x\ry", "x\u{0}y", "x\u{1B}y", "x\u{202E}y", "x\u{FF02}y", "a..b",
                   "..\\Windows\\System32\\cmd.exe", "\(guid)\\..\\..\\cmd.exe", "C:\\Windows\\System32\\cmd.exe", "\\\\server\\share\\x.exe",
                   "a\\\\b", "\\x", "x\\", " x", "x ", "https://example.com/", "\(calculator),/root,C:\\", "x\" & calc & \"", "a&b", "a|b",
                   "a;b", "%COMSPEC%", "a^b", "a<b", "a>b", "$env:x", "a/b", "a*b", "a?b", "a=b", String(repeating: "a", count: 1025)] {
            XCTAssertFalse(HvfGuestStartApps.isAppID(id), id.debugDescription)
            XCTAssertNil(HvfGuestStartApps.launchCommand(id), id.debugDescription)
        }
        XCTAssertTrue(HvfGuestCommand.relayProtocolVerbs.isSuperset(of: ["STARTAPPS", "STARTAPP"]), "the relay sends them raw, never as RUN")
    }

    func testOnlyTheQuestionsOwnFrameAnswersItSortedAndOncePerAppID() throws {
        var request = HvfGuestStartAppsRequest(now: now)
        XCTAssertTrue(request.command.hasPrefix("STARTAPPS "))
        XCTAssertNotNil(UUID(uuidString: String(request.command.dropFirst("STARTAPPS ".count))))
        let other = "STARTAPPS \(UUID().uuidString)"
        XCTAssertNil(request.consume(lines: [
            row("Before", "Before.App"), "BVAGENT CMD \(other) exit=0", row("Other", "Other.App"), "BVAGENT END \(other)",
        ], now: now))
        XCTAssertNil(request.consume(lines: ["BVAGENT CMD \(request.command) exit=0", row("Notepad++", notepad) + "\r",
                                             "not a row", row("Calculator", calculator)], now: now))
        let apps = try XCTUnwrap(request.consume(lines: [row("Calculator again", calculator.uppercased()), row("Paint", "Microsoft.Paint_8wekyb3d8bbwe!App"),
                                                         "BVAGENT END \(request.command)\r"], now: now)).get()
        XCTAssertEqual(apps.map(\.name), ["Calculator", "Notepad++", "Paint"])
        XCTAssertEqual(apps.first?.appID, calculator)

        var empty = HvfGuestStartAppsRequest(now: now)
        XCTAssertEqual(try XCTUnwrap(empty.consume(lines: ["BVAGENT CMD \(empty.command) exit=0", "", "BVAGENT END \(empty.command)"], now: now)).get(), [])

        // The probe prints the rows after `| ` (guest_text.rs guest_lines); a printed END ends nothing.
        var prefixed = HvfGuestStartAppsRequest(now: now)
        let listed = try XCTUnwrap(prefixed.consume(lines: ["BVAGENT CMD \(prefixed.command) exit=0", "| " + row("Calculator", calculator) + "\r",
                                                             "| BVAGENT END \(prefixed.command)", "| ", "BVAGENT END \(prefixed.command)"], now: now)).get()
        XCTAssertEqual(listed.map(\.appID), [calculator])
    }

    func testAFailedOldRestartedOrSilentAgentEndsTheQuestion() {
        for exit in ["1", "255", "-1"] {
            var request = HvfGuestStartAppsRequest(now: now)
            XCTAssertEqual(request.consume(lines: ["BVAGENT CMD \(request.command) exit=\(exit)", "BVSTARTAPPS unavailable"], now: now),
                           .failure(.unavailable), exit)
        }
        for marker in ["BVAGENT READY host=WIN t=1", "BVAGENT re-READY WIN t=2", "BVAGENT SERVICE start t=2", "PSCI SYSTEM_RESET: reboot 1/8"] {
            var request = HvfGuestStartAppsRequest(now: now)
            XCTAssertNil(request.consume(lines: ["BVAGENT CMD \(request.command) exit=0"], now: now))
            XCTAssertEqual(request.consume(lines: [marker], now: now), .failure(.restarted), marker)
        }
        var request = HvfGuestStartAppsRequest(now: now)
        XCTAssertNil(request.consume(lines: [], now: now.addingTimeInterval(29)))
        XCTAssertEqual(request.consume(lines: [], now: now.addingTimeInterval(30)), .failure(.expired))
    }

    func testRowsPastTheAppAndByteLimitsAreDropped() throws {
        var request = HvfGuestStartAppsRequest(now: now)
        let rows = (0...HvfGuestStartApps.maximumApps).map { row(String(format: "App %04d", $0), String(format: "Vendor.App%04d_abc!App", $0)) }
        let apps = try XCTUnwrap(request.consume(lines: ["BVAGENT CMD \(request.command) exit=0"] + rows + ["BVAGENT END \(request.command)"], now: now)).get()
        XCTAssertEqual(apps.count, HvfGuestStartApps.maximumApps)

        var large = HvfGuestStartAppsRequest(now: now)
        let filler = Array(repeating: String(repeating: "x", count: 8000), count: HvfGuestStartApps.maximumBytes / 8000 + 1)
        let kept = try XCTUnwrap(large.consume(lines: ["BVAGENT CMD \(large.command) exit=0", row("Calculator", calculator)] + filler
                                               + [row("Paint", "Microsoft.Paint_8wekyb3d8bbwe!App"), "BVAGENT END \(large.command)"], now: now)).get()
        XCTAssertEqual(kept.map(\.name), ["Calculator"], "past the byte limit nothing more is kept")
    }

    func testALaunchEndsWithItsOwnAnswer() throws {
        let app = HvfGuestStartApp(name: "Calculator", appID: calculator)
        let launch = try XCTUnwrap(HvfGuestStartAppLaunch(app: app, now: now))
        XCTAssertEqual(launch.command, "STARTAPP " + b64(calculator))
        let other = "STARTAPP " + b64(notepad)
        XCTAssertNil(launch.consume(lines: ["BVAGENT CMD \(other) exit=1"], now: now))
        XCTAssertEqual(launch.consume(lines: ["BVAGENT CMD \(launch.command) exit=0"], now: now), .opened)
        XCTAssertEqual(launch.consume(lines: ["BVAGENT CMD \(launch.command) exit=1"], now: now), .refused)
        XCTAssertEqual(launch.consume(lines: ["BVAGENT SERVICE start t=9"], now: now), .gone)
        XCTAssertEqual(launch.consume(lines: [], now: now.addingTimeInterval(30)), .gone)
        XCTAssertNil(HvfGuestStartAppLaunch(app: HvfGuestStartApp(name: "x", appID: "x\" & calc"), now: now))
    }

    /// Up to 40 entries, apps before Windows' own tools, documents and uninstallers, shown alphabetically.
    func testTheMenuShowsFortyAppsBeforeWindowsToolsAlphabetically() {
        let tools = ["Command Prompt": "{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\cmd.exe",
                     "Aa Character Map": "{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\charmap.exe",
                     "Aa Readme": "{6D809377-6AF0-444B-8957-A3773F02200E}\\Vendor\\readme.txt",
                     "Aa Uninstall Vendor": "{6D809377-6AF0-444B-8957-A3773F02200E}\\Vendor\\uninstall.exe"]
        let apps = (1...38).map { HvfGuestStartApp(name: String(format: "App %02d", 39 - $0), appID: String(format: "Vendor.App%02d_abc!App", $0)) }
            + tools.map { HvfGuestStartApp(name: $0.key, appID: $0.value) }
        let menu = HvfGuestStartApps.menuApps(apps)
        XCTAssertEqual(menu.count, 40)
        XCTAssertEqual(menu.map(\.name), ["Aa Character Map", "Aa Readme"] + (1...38).map { String(format: "App %02d", $0) },
                       "38 apps, then the first two others alphabetically, all shown alphabetically")
        XCTAssertEqual(HvfGuestStartApps.menuApps(Array(apps.prefix(3))).map(\.name), ["App 36", "App 37", "App 38"])
    }

    func testLocalizedUninstallersDoNotPushAppsOutOfTheMenu() {
        let folder = "{6D809377-6AF0-444B-8957-A3773F02200E}\\Vendor\\"
        let apps = (1..<HvfGuestStartApps.menuLimit).map {
            HvfGuestStartApp(name: String(format: "App %02d", $0), appID: "Demo.App\($0)")
        } + [HvfGuestStartApp(name: "Vendor Utilities", appID: folder + "UninstallTool.exe")]
        let uninstallers = [
            HvfGuestStartApp(name: "Aa Vendor deinstallieren", appID: folder + "unins000.exe"),
            HvfGuestStartApp(name: "Aa Désinstaller Vendor", appID: folder + "Uninstall.exe"),
            HvfGuestStartApp(name: "Aa Vendor をアンインストールする", appID: folder + "uninst.exe"),
        ]
        XCTAssertEqual(HvfGuestStartApps.menuApps(uninstallers + apps), apps)
        XCTAssertEqual(HvfGuestStartApps.menuApps(uninstallers), HvfGuestStartApps.sorted(uninstallers),
                       "with room left they are still listed")
    }

    func testTheReadyMarker() {
        XCTAssertTrue(HvfGuestStartApps.advertised("WIN v3-share2 putdata bigfile startapps agent=0123456789abcdef update=pending"))
        XCTAssertTrue(HvfGuestStartApps.advertised("BVAGENT re-READY host=WIN v3-share2 startapps (handshake) t=4"))
        for old in ["WIN v3-share2 putdata bigfile", "WIN v3-share2 putdata bigfile agent=0123456789abcdef", "WIN startappsx", "STARTAPPS"] {
            XCTAssertFalse(HvfGuestStartApps.advertised(old), old)
        }
    }
}

#if canImport(AppKit)
import AppKit
import SwiftUI

/// The submenu's state follows the session in front: no VM, a VM not yet ready, a paused one, or an agent without the
/// marker each say why in one sentence; the marker comes from READY and from an agent restart's re-READY.
@MainActor
final class HvfGuestStartAppsMenuTests: XCTestCase {
    func testWithoutTheMarkerOrARunningGuestTheSubmenuSaysWhy() {
        XCTAssertEqual(HvfVirtualMachineMenuState(session: nil).windowsAppsUnavailable, HvfGuestStartApps.notRunning)
        let session = makeSession()
        XCTAssertEqual(HvfVirtualMachineMenuState(session: session).windowsAppsUnavailable, HvfGuestStartApps.notRunning, "stopped")
        session.connectionState = .booting
        XCTAssertEqual(HvfVirtualMachineMenuState(session: session).windowsAppsUnavailable, HvfGuestStartApps.notReady)

        for event in BvAgentEvent.parse(lines: ["BVAGENT READY host=WIN v3-share2 putdata bigfile agent=0123456789abcdef t=5"]) {
            session.handle(event)
        }
        XCTAssertEqual(session.connectionState, .connected(host: "WIN v3-share2 putdata bigfile agent=0123456789abcdef"))
        XCTAssertEqual(session.guestToolsID, "0123456789abcdef")
        XCTAssertEqual(HvfVirtualMachineMenuState(session: session).windowsAppsUnavailable, HvfGuestStartApps.notReady, "no service yet")
        session.serviceStarted = true
        XCTAssertEqual(HvfVirtualMachineMenuState(session: session).windowsAppsUnavailable, HvfGuestStartApps.agentTooOld,
                       "an older agent is never asked")
        let old = HvfGuestStartAppsController(session: session)
        XCTAssertFalse(old.refresh())
        XCTAssertFalse(old.launch(HvfGuestStartApp(name: "Calculator", appID: "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.config.ctlFilePath), "nothing went to the guest")

        for event in BvAgentEvent.parse(lines: ["BVAGENT re-READY WIN v3-share2 putdata bigfile startapps agent=fedcba9876543210 t=9"]) {
            session.handle(event)
        }
        XCTAssertEqual(session.guestToolsID, "fedcba9876543210")
        XCTAssertNil(HvfVirtualMachineMenuState(session: session).windowsAppsUnavailable, "the updated agent takes the verbs")
        session.pause = .paused
        XCTAssertEqual(HvfVirtualMachineMenuState(session: session).windowsAppsUnavailable, HvfGuestStartApps.paused)
        session.pause = .running
        session.handle(.ready(host: "WIN v3-share2", tMs: 12))
        XCTAssertNil(session.guestToolsID)
        XCTAssertEqual(HvfVirtualMachineMenuState(session: session).windowsAppsUnavailable, HvfGuestStartApps.agentTooOld,
                       "a rolled-back agent loses it again")
    }

    /// The list goes out as `STARTAPPS <id>`, its frame in run.log fills the menu, a stale list is asked again only
    /// after HvfGuestStartAppsController.staleAfter, and a refused launch tells the user.
    func testTheControllerAsksLaunchesAndReportsARefusal() throws {
        let session = makeSession(marker: true)
        let controller = HvfGuestStartAppsController(session: session)
        var notices: [String] = []
        controller.onNotice = { notices.append($0) }
        XCTAssertEqual(controller.statusText, HvfGuestStartApps.notLoaded)
        XCTAssertTrue(controller.refresh())
        XCTAssertEqual(controller.status, .loading)
        XCTAssertFalse(controller.refresh(), "one question at a time")
        let question = try XCTUnwrap(sent().last)
        XCTAssertTrue(question.hasPrefix("STARTAPPS "), question)
        try log(["BVAGENT CMD \(question) exit=0",
                 Data("Calculator".utf8).base64EncodedString() + "|" + Data("Microsoft.WindowsCalculator_8wekyb3d8bbwe!App".utf8).base64EncodedString(),
                 "garbage", "BVAGENT END \(question)"], session)
        controller.poll()
        XCTAssertEqual(controller.status, .loaded)
        let calculator = try XCTUnwrap(controller.menuApps.first)
        XCTAssertEqual(controller.menuApps, [HvfGuestStartApp(name: "Calculator", appID: "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App")])

        controller.loadIfStale()
        XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPPS ") }.count, 1, "a fresh list is not asked again")
        controller.loadIfStale(now: Date().addingTimeInterval(HvfGuestStartAppsController.staleAfter + 1))
        XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPPS ") }.count, 2)
        let again = try XCTUnwrap(sent().last)
        try log(["BVAGENT CMD \(again) exit=1", "BVSTARTAPPS unavailable", "BVAGENT END \(again)"], session)
        controller.poll()
        XCTAssertEqual(controller.status, .failed(HvfGuestStartApps.listUnavailable))
        XCTAssertEqual(controller.apps.count, 1, "the last list stays")

        XCTAssertTrue(controller.launch(calculator))
        let launch = try XCTUnwrap(sent().last)
        XCTAssertEqual(launch, "STARTAPP " + Data(calculator.appID.utf8).base64EncodedString())
        try log(["BVAGENT CMD \(launch) exit=1", "BVSTARTAPP failed", "BVAGENT END \(launch)"], session)
        controller.poll()
        XCTAssertEqual(notices, [HvfGuestStartApps.launchFailed("Calculator")])
        XCTAssertTrue(controller.launch(calculator))
        try log(["BVAGENT CMD \(launch) exit=0", "BVSTARTAPP ok", "BVAGENT END \(launch)"], session)
        controller.poll()
        XCTAssertEqual(notices.count, 1, "an opened app says nothing")
    }

    func testOnlyConfirmedLaunchesLeadTheCappedMenuWithoutReorderingAllApps() throws {
        let display = HvfDisplayWindowState(session: makeSession(marker: true))
        let controller = display.startApps
        controller.onNotice = nil // No modal alert on refusal.
        let limit = HvfGuestStartApps.menuLimit
        let count = limit + HvfGuestStartAppsController.recentLimit + 1
        let apps = (1...count).map {
            HvfGuestStartApp(name: String(format: "App %02d", $0), appID: "Demo.App\($0)")
        }
        XCTAssertTrue(controller.refresh())
        try answerApps(display, apps: apps)
        let initial = Array(apps.prefix(limit))
        XCTAssertEqual(controller.menuApps, initial)
        let extra = apps[limit]
        XCTAssertTrue(controller.launch(extra))
        XCTAssertEqual(controller.menuApps, initial, "sending STARTAPP isn't success")
        let command = try XCTUnwrap(sent().last)
        try log(["BVAGENT CMD \(command) exit=1"], display.session)
        controller.poll()
        XCTAssertEqual(controller.menuApps, initial, "Windows refused the launch")

        func open(_ app: HvfGuestStartApp) throws {
            XCTAssertTrue(controller.launch(app))
            let command = try XCTUnwrap(sent().last)
            try log(["BVAGENT CMD \(command) exit=0"], display.session)
            controller.poll()
        }
        try open(extra)
        XCTAssertEqual(controller.menuApps, [extra] + Array(initial.dropLast()))
        try open(apps[1])
        try open(extra)
        XCTAssertEqual(controller.menuApps, [extra, apps[1], apps[0]] + Array(initial.dropFirst(2).dropLast()))
        for app in apps.dropFirst(limit + 1) { try open(app) }
        let recent = Array(apps.suffix(HvfGuestStartAppsController.recentLimit).reversed())
        XCTAssertEqual(controller.menuApps, recent + Array(initial.dropLast(recent.count)))
        XCTAssertEqual(controller.apps, apps)
    }

    func testRecentsFollowTheCurrentListAndEndAtReboot() throws {
        let session = makeSession(marker: true)
        let display = HvfDisplayWindowState(session: session)
        let controller = display.startApps
        let first = HvfGuestStartApp(name: "Calculator", appID: "Demo.Calculator")
        let old = HvfGuestStartApp(name: "Paint", appID: "Demo.Paint")
        let renamed = HvfGuestStartApp(name: "Paint Pro", appID: "DEMO.PAINT")
        let removed = HvfGuestStartApp(name: "Writer", appID: "Demo.Writer")
        XCTAssertTrue(controller.refresh())
        try answerApps(display, apps: [first, old, removed])
        for app in [old, removed] {
            XCTAssertTrue(controller.launch(app))
            let command = try XCTUnwrap(sent().last)
            try log(["BVAGENT CMD \(command) exit=0"], session)
            controller.poll()
        }
        XCTAssertEqual(controller.menuApps, [removed, old, first])
        XCTAssertTrue(controller.refresh())
        try answerApps(display, apps: [first, renamed])
        XCTAssertEqual(controller.menuApps, [renamed, first])
        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        session.handle(.ready(host: "WIN startapps", tMs: 2))
        session.handle(.serviceStart(tMs: 3))
        XCTAssertTrue(controller.refresh())
        try answerApps(display, apps: [first, renamed])
        XCTAssertEqual(controller.menuApps, [first, renamed])
    }

    func testARefusalCanReportARebootWhileShowingTheNotice() throws {
        let session = makeSession(marker: true)
        let display = HvfDisplayWindowState(session: session)
        XCTAssertTrue(display.startApps.refresh())
        try answerApps(display)
        let app = try XCTUnwrap(display.startApps.apps.first)
        XCTAssertTrue(display.startApps.launch(app))
        let launch = try XCTUnwrap(sent().last)
        display.startApps.onNotice = { _ in session.handle(.unknown(HvfGuestResetRecord.processRecreation)) }
        try log(["BVAGENT CMD \(launch) exit=1", "BVSTARTAPP failed", "BVAGENT END \(launch)"], session)
        display.startApps.poll()
        XCTAssertTrue(display.startApps.apps.isEmpty)
        XCTAssertEqual(display.startApps.status, .idle)
    }

    func testFirstDockMenuCanShowPinsWithoutOpeningAnotherMenuAfterBoot() throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let suite = "dock-pins-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = makeSession()
        session.config.libraryContext = HvfLibraryLaunchContext(config: f.config("work"), rootURL: f.root)
        defaults.set(["demo.calculator!app"], forKey: HvfGuestStartApps.pinsKey(root: f.root, slug: "work"))
        let display = HvfDisplayWindowState(session: session, pinDefaults: defaults)
        for boot in 1...2 {
            session.handle(.ready(host: "WIN startapps", tMs: 1))
            session.poll()
            XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPPS ") }.count, boot - 1, "wait for the service")
            session.serviceStarted = true
            session.poll()
            session.poll()
            XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPPS ") }.count, boot)
            try answerApps(display)
            let menu = try XCTUnwrap(HvfDockMenu.make(displays: [display]))
            XCTAssertNotNil(menu.item(withTitle: "Calculator")?.image)
            let key = HvfGuestStartApps.pinsKey(root: f.root, slug: "work")
            XCTAssertEqual(defaults.dictionary(forKey: key)?["demo.calculator!app"] as? String, "Calculator")
            XCTAssertFalse(sent().contains { $0.hasPrefix("STARTAPP ") })
            session.guestBootChanged()
        }
    }

    func testStartingWithAPinWaitsForThisBootsListAndOpensTheCurrentAppOnce() throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let suite = "open-pin-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = f.library(), config = f.config()
        library.pinDefaults = defaults
        let session = makeSession(marker: true)
        session.config.libraryContext = HvfLibraryLaunchContext(config: config, rootURL: f.root)
        let display = HvfDisplayWindowState(session: session, pinDefaults: defaults)
        let apps = display.startApps
        apps.onNotice = { XCTFail($0) }
        XCTAssertTrue(apps.refresh())
        try answerApps(display)
        apps.togglePin(try XCTUnwrap(apps.apps.first))
        XCTAssertTrue(library.pinnedWindowsApps(for: f.config("home")).isEmpty)
        let pin = try XCTUnwrap(library.pinnedWindowsApps(for: config).first)
        XCTAssertEqual(pin.name, "Calculator")

        session.guestBootChanged()
        session.connectionState = .booting
        apps.openAfterStart(pin)
        session.handle(.ready(host: "WIN v3-share2", tMs: 1))
        XCTAssertFalse(sent().contains("BVUPDATE STARTAPPS"))
        session.agentServiceStarted()
        session.poll()
        session.poll()
        XCTAssertEqual(sent().filter { $0 == "BVUPDATE STARTAPPS" }.count, 1)
        XCTAssertEqual(apps.opening, pin)
        XCTAssertEqual(apps.status, .idle, "wait for the updated agent")
        session.handle(.ready(host: "WIN startapps", tMs: 2))
        session.poll()
        XCTAssertEqual(apps.status, .loading)
        XCTAssertFalse(sent().contains { $0.hasPrefix("STARTAPP ") })
        let current = HvfGuestStartApp(name: "계산기", appID: "DEMO.Calculator!App")
        try answerApps(display, apps: [current])
        XCTAssertNil(apps.opening)
        XCTAssertEqual(library.pinnedWindowsApps(for: config).first?.name, current.name)
        XCTAssertTrue(apps.refresh())
        try answerApps(display, apps: [current])
        XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPP ") }, [try XCTUnwrap(HvfGuestStartApps.launchCommand(current.appID))])
    }

    func testCancelledRestartedAndMissingPinsNeverLaunchAndStalePinsCanBeRemoved() throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let suite = "missing-pin-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = f.library(), config = f.config()
        library.pinDefaults = defaults
        let key = HvfGuestStartApps.pinsKey(root: f.root, slug: config.slug)
        defaults.set(["demo.calculator!app": "Calculator"], forKey: key)
        let session = makeSession(marker: true)
        session.config.libraryContext = HvfLibraryLaunchContext(config: config, rootURL: f.root)
        let display = HvfDisplayWindowState(session: session, pinDefaults: defaults)
        let apps = display.startApps
        var notices = [String]()
        apps.onNotice = { notices.append($0) }
        let pin = try XCTUnwrap(library.pinnedWindowsApps(for: config).first)
        apps.openAfterStart(pin)
        XCTAssertEqual(apps.status, .loading)
        apps.cancelOpening()
        try answerApps(display)
        XCTAssertNil(apps.opening)
        session.guestBootChanged()
        apps.openAfterStart(pin)
        XCTAssertEqual(apps.opening, pin)
        session.guestBootChanged()
        XCTAssertNil(apps.opening)
        session.handle(.ready(host: "WIN startapps", tMs: 3))
        session.serviceStarted = true
        session.poll()
        try answerApps(display, id: "Different.Calculator!App")
        XCTAssertTrue(notices.isEmpty)
        apps.openAfterStart(pin)
        XCTAssertEqual(notices.count, 1, "same name, different app")
        XCTAssertFalse(sent().contains { $0.hasPrefix("STARTAPP ") })
        library.unpinWindowsApp(pin, for: config)
        XCTAssertNil(defaults.object(forKey: key))
        session.guestBootChanged()
        XCTAssertFalse(apps.isPinned(pin), "an open VM window also forgets a pin removed from the library")
        XCTAssertNil(session.pinnedAppsWaiting)
    }

    func testDockOffersStoppedPinsWithoutMakingSessionsAndIgnoresAStaleChoice() throws {
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let suite = "dock-off-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = f.config("work")
        var other = f.config("home")
        other.name = vm.name
        f.save(vm)
        f.save(other)
        let library = f.library()
        library.pinDefaults = defaults
        let key = HvfGuestStartApps.pinsKey(root: f.root, slug: vm.slug)
        defaults.set(["demo.notes": "Notepad", "demo.calc": "Calculator"], forKey: key)
        let menu = try XCTUnwrap(HvfDockMenu.make(displays: [], library: library))
        let submenu = try XCTUnwrap(menu.item(withTitle: "Start work (work) and Open App")?.submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Calculator", "Notepad"])
        XCTAssertEqual(menu.items.count, 1)
        let item = try XCTUnwrap(submenu.items.first)
        let target = try XCTUnwrap(item.target as? HvfMenuAction)
        defaults.removeObject(forKey: key)
        XCTAssertNil(HvfDockMenu.make(displays: [], library: library))
        target.run()
        XCTAssertTrue(library.hvfRuntimeSessions.sessions.isEmpty)
        XCTAssertTrue(library.cachedControlModels.isEmpty)

        // Closing the display with Keep Running must not take its pins out of the Dock.
        defaults.set(["demo.notes": "Notepad"], forKey: key)
        let session = try XCTUnwrap(library.hvfRuntimeSession(for: vm))
        session.handle(.ready(host: "WIN startapps", tMs: 1))
        session.handle(.serviceStart(tMs: 2))
        let title = "Open App in work (work)"
        let background = try XCTUnwrap(HvfDockMenu.make(displays: [], library: library))
        let app = try XCTUnwrap(background.item(withTitle: title)?.submenu?.items.first)
        XCTAssertEqual(app.title, "Notepad")
        let display = HvfDisplayWindowState(session: session, pinDefaults: defaults)
        XCTAssertNil(HvfDockMenu.make(displays: [display], library: library)?.item(withTitle: title))
        let note = try XCTUnwrap(library.savedWindowsApps(for: vm).first)
        XCTAssertTrue(display.startApps.isPinned(note))
        library.unpinWindowsApp(note, for: vm, displays: [display])
        XCTAssertFalse(display.startApps.isPinned(note))
        XCTAssertTrue(library.savedWindowsApps(for: vm).isEmpty)
        defaults.set(["demo.notes": "Notepad"], forKey: key)
        let active = HvfDockMenu.appIsActive
        defer { HvfDockMenu.appIsActive = active }
        HvfDockMenu.appIsActive = { true }
        session.connectionState = .stopped
        try XCTUnwrap(app.target as? HvfMenuAction).run()
        XCTAssertEqual(session.connectionState, .stopped)
        XCTAssertTrue(library.cachedControlModels.isEmpty)
        let stopped = HvfDockMenu.make(displays: [display], library: library)
        XCTAssertNotNil(stopped?.item(withTitle: "Start work (work) and Open App"), "A stopped display has no app list of its own")
    }

    func testPinnedAppsUseThisVMsCurrentListEvenAfterReopening() throws {
        let suite = "app-pins-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        let session = makeSession(marker: true)
        session.config.libraryContext = HvfLibraryLaunchContext(config: f.config("work"), rootURL: f.root)
        let display = HvfDisplayWindowState(session: session, pinDefaults: defaults)
        let list = (0...HvfGuestStartApps.menuLimit).map { HvfGuestStartApp(name: "App \($0)", appID: "Demo.App\($0)") }
        let last = try XCTUnwrap(list.last)
        XCTAssertTrue(display.startApps.refresh())
        try answerApps(display, apps: list)
        XCTAssertFalse(display.startApps.menuApps.contains(last))
        display.startApps.togglePin(last)
        XCTAssertEqual(display.startApps.menuApps.first, last)
        XCTAssertEqual(display.startApps.menuApps.count, HvfGuestStartApps.menuLimit)
        XCTAssertEqual(display.startApps.apps, list)
        XCTAssertFalse(sent().contains { $0.hasPrefix("STARTAPP ") })

        let reopened = HvfDisplayWindowState(session: session, pinDefaults: defaults)
        XCTAssertTrue(reopened.startApps.menuApps.isEmpty, "a pin alone never offers an old launch target")
        let renamed = HvfGuestStartApp(name: "작업", appID: last.appID.uppercased())
        XCTAssertTrue(reopened.startApps.refresh())
        try answerApps(reopened, apps: [list[0], renamed])
        XCTAssertEqual(reopened.startApps.menuApps.first, renamed)
        let dock = try XCTUnwrap(HvfDockMenu.make(displays: [reopened]))
        XCTAssertNotNil(dock.item(withTitle: renamed.name)?.image)
        XCTAssertTrue(reopened.startApps.launch(renamed))
        let launch = try XCTUnwrap(sent().last)
        XCTAssertEqual(launch, HvfGuestStartApps.launchCommand(renamed.appID))
        try log(["BVAGENT CMD \(launch) exit=0"], session)
        reopened.startApps.poll()
        XCTAssertEqual(reopened.startApps.menuApps, [renamed, list[0]], "a recent, pinned app appears only once")
        XCTAssertTrue(reopened.startApps.refresh())
        try answerApps(reopened, apps: [list[0]])
        XCTAssertEqual(reopened.startApps.menuApps, [list[0]])
        session.config.libraryContext = HvfLibraryLaunchContext(config: f.config("home"), rootURL: f.root)
        XCTAssertFalse(HvfGuestStartAppsController(session: session, pinDefaults: defaults).isPinned(renamed))
    }

    /// AppKit tracks an open menu in the event-tracking run-loop mode: the reply is read there too, so the menu
    /// that asked fills in while it stays open.
    func testTheListArrivesWhileTheMenuThatAskedIsStillOpen() throws {
        // As NSApplication does: the menu's tracking mode is one of the main run loop's common modes.
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
        let session = makeSession(marker: true)
        let controller = HvfGuestStartAppsController(session: session)
        XCTAssertTrue(controller.refresh())
        let question = try XCTUnwrap(sent().last)
        try log(["BVAGENT CMD \(question) exit=0",
                 Data("Calculator".utf8).base64EncodedString() + "|" + Data("Microsoft.WindowsCalculator_8wekyb3d8bbwe!App".utf8).base64EncodedString(),
                 "BVAGENT END \(question)"], session)
        let end = Date().addingTimeInterval(2)
        while controller.status != .loaded, Date() < end {
            _ = RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(controller.status, .loaded, "read during menu tracking, without a manual poll")
    }

    func testDockKeepsTheWindowSwitcherAndRecentAppsCloseWithALongAppList() throws {
        let display = HvfDisplayWindowState(session: makeSession(marker: true))
        let apps = (1...HvfGuestStartApps.menuLimit).map {
            HvfGuestStartApp(name: "App \($0)", appID: "Demo.App\($0)")
        }
        let current = try XCTUnwrap(apps.last)
        XCTAssertTrue(display.startApps.refresh())
        try answerApps(display, apps: apps)
        XCTAssertTrue(display.startApps.launch(current))
        try log(["BVAGENT CMD \(try XCTUnwrap(sent().last)) exit=0"], display.session)
        display.startApps.poll()

        let menu = try XCTUnwrap(HvfDockMenu.make(displays: [display]))
        XCTAssertLessThan(menu.numberOfItems, 16)
        XCTAssertNotNil(menu.item(withTitle: current.name))
        XCTAssertNotNil(menu.item(withTitle: "All Apps…"))
        let more = try XCTUnwrap(menu.item(withTitle: "More Windows Apps")?.submenu)
        let shown = (menu.items + more.items).map(\.title).filter { $0.hasPrefix("App ") }
        XCTAssertEqual(shown, display.startApps.menuApps.map(\.name))
        let wasActive = HvfDockMenu.appIsActive
        defer { HvfDockMenu.appIsActive = wasActive }
        HvfDockMenu.appIsActive = { true }
        try XCTUnwrap(menu.item(withTitle: "Show Open Windows")?.target as? HvfMenuAction).run()
        XCTAssertEqual(display.sheet, .windows)
        display.sheet = nil
        let last = try XCTUnwrap(display.startApps.menuApps.last)
        try XCTUnwrap(more.items.last?.target as? HvfMenuAction).run()
        XCTAssertEqual(sent().last, HvfGuestStartApps.launchCommand(last.appID))
    }

    func testDockChoiceWaitingForActivationDoesNotLaunchOnANewBoot() throws {
        let session = makeSession(marker: true)
        let display = HvfDisplayWindowState(session: session)
        XCTAssertTrue(display.startApps.refresh())
        try answerApps(display)
        func choice() throws -> HvfMenuAction {
            let menu = try XCTUnwrap(HvfDockMenu.make(displays: [display]))
            return try XCTUnwrap(menu.item(withTitle: "Calculator")?.target as? HvfMenuAction)
        }

        let active = HvfDockMenu.appIsActive, activate = HvfDockMenu.activateApp
        defer { HvfDockMenu.appIsActive = active; HvfDockMenu.activateApp = activate }
        HvfDockMenu.appIsActive = { false }
        HvfDockMenu.activateApp = {}
        let old = try choice()
        old.run()
        session.handle(.unknown("PSCI SYSTEM_RESET: reboot 1/3"))
        session.handle(.ready(host: "WIN startapps", tMs: 2))
        session.handle(.serviceStart(tMs: 3))
        guard display.startApps.unavailableReason == nil else { return XCTFail("New boot must accept launches") }
        old.run() // The menu was already open when Windows restarted.
        let finished = expectation(description: "Dock actions drained")
        HvfDockMenu.whenActive { finished.fulfill() }
        wait(for: [finished], timeout: 2)
        XCTAssertFalse(sent().contains { $0.hasPrefix("STARTAPP ") })

        HvfDockMenu.appIsActive = { true }
        display.startApps.loadIfStale()
        try answerApps(display)
        try choice().run()
        XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPP ") }.count, 1)
    }

    func testOpenTheSharedFolderOnEitherSideOnlyWhileConfigured() throws {
        let session = makeSession(marker: true)
        let display = HvfDisplayWindowState(session: session)
        var revealed: URL?
        session.revealInFinder = { revealed = $0 }
        var message: String?
        display.startApps.onNotice = { message = $0 }
        XCTAssertFalse(HvfVirtualMachineMenuState(session: session).sharesFolder)
        session.config.shareHostDir = session.config.evidenceDir
        session.config.shareGuestDir = "C:\\My files & notes"
        let older = HvfVirtualMachineMenuState(session: session)
        XCTAssertTrue(older.sharesFolder)
        XCTAssertFalse(older.opensWindowsShare)
        display.perform(.showSharedFolder)
        XCTAssertEqual(revealed?.path, session.config.evidenceDir)

        try log(["BVAGENT re-READY host=WIN startapps openshare t=2"], session)
        session.poll()
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).opensWindowsShare)
        display.perform(.openWindowsShare)
        let command = try XCTUnwrap(sent().last)
        XCTAssertTrue(command.hasPrefix("OPENSHARE "))
        XCTAssertNotNil(UUID(uuidString: String(command.dropFirst("OPENSHARE ".count))))
        try log(["BVAGENT CMD \(command) exit=1", "| BVOPENSHARE missing", "BVAGENT END \(command)"], session)
        display.startApps.poll()
        XCTAssertEqual(message, HvfGuestStartApps.shareFailed)
        try log([HvfGuestResetRecord.processRecreation], session)
        display.perform(.openWindowsShare)
        XCTAssertFalse(HvfVirtualMachineMenuState(session: session).opensWindowsShare)
        XCTAssertEqual(sent().filter { $0.hasPrefix("OPENSHARE ") }.count, 1)
    }

    func testOpenCopyWaitsForItsOwnListingAndForgetsTheNumberAfterAnAgentRestart() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let session = makeSession(marker: true)
        session.config.shareHostDir = session.config.evidenceDir
        session.config.shareGuestDir = "C:\\Main"
        var saved = fixture.config()
        let copy = VMConfig.WindowsCopyFolder.make(source: fixture.root.appendingPathComponent("Work"), others: [])
        saved.additionalWindowsFolders = [copy]
        session.config.libraryContext = .init(config: saved, rootURL: fixture.root)
        let display = HvfDisplayWindowState(session: session)
        try log(["BVAGENT re-READY host=WIN startapps openshare t=2", "BVAGENT COPYFOLDER 1 root-state blocked"], session)
        session.poll()
        XCTAssertTrue(session.sharedFolderNotice?.text.contains("Work") == true)
        XCTAssertFalse(session.shareRootNotice.isBlocked)
        XCTAssertFalse(display.startApps.openSharedFolder(number: 1))
        try log(["BVAGENT COPYFOLDER 1 root-state ready", "BVAGENT COPYFOLDER 1 listed"], session)
        session.poll()
        XCTAssertNil(session.sharedFolderNotice)
        XCTAssertEqual(HvfVirtualMachineMenuState(session: session).listedCopies, [1])
        display.perform(.openCopy(copy))
        let command = try XCTUnwrap(sent().last)
        XCTAssertTrue(command.hasPrefix("OPENSHARE 1 "))
        XCTAssertNotNil(UUID(uuidString: String(command.dropFirst("OPENSHARE 1 ".count))))
        try log(["BVAGENT re-READY host=WIN startapps openshare t=3"], session)
        session.poll()
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).listedCopies.isEmpty)
        XCTAssertFalse(display.startApps.openSharedFolder(number: 1))
    }

    func testWindowsAppsMenuWaitsForTheNewBootsList() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Requires NSHostingMenu") }
        let session = makeSession(marker: true)
        let display = HvfDisplayWindowState(session: session)
        let target = HvfVirtualMachineMenuTarget.shared
        target.became(display)
        defer { target.resigned(display) }
        target.menuBarOpened()
        try answerApps(display, id: "Old.Calculator!App")
        let menu = NSHostingMenu(rootView: HvfVirtualMachineMenuContent())
        @MainActor func item(_ title: String) throws -> NSMenuItem {
            // SwiftUI publishes the replacement rows on the next run-loop turn.
            let end = Date().addingTimeInterval(2)
            var row: NSMenuItem?
            repeat {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                menu.update()
                let apps = try XCTUnwrap(menu.item(withTitle: "Windows Apps")?.submenu)
                apps.update()
                row = apps.item(withTitle: title)
            } while row == nil && Date() < end
            return try XCTUnwrap(row, title)
        }
        // Invoke the rendered item's own callback without NSApp or a window.
        @MainActor func choose(_ item: NSMenuItem) throws {
            let callback = try XCTUnwrap(item.target)
            _ = callback.perform(try XCTUnwrap(item.action), with: item)
        }
        let old = try item("Calculator")
        try choose(old)
        // The default-mode log timer has not fired while the native menu tracks the mouse.
        try log([HvfGuestResetRecord.processRecreation, "BVAGENT READY host=WIN startapps t=2",
                 "BVAGENT SERVICE start t=3"], session)
        try choose(old)
        session.poll()
        guard display.startApps.unavailableReason == nil else { return XCTFail("New boot must accept launches") }
        try choose(old) // Before SwiftUI updates the menu.
        XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPP ") }.count, 1)
        target.menuBarOpened()
        XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPPS ") }.count, 2)
        XCTAssertNil(try item(HvfGuestStartApps.loading).menu?.item(withTitle: "Calculator"))
        try answerApps(display, id: "New.Calculator!App")
        try choose(item("Calculator"))
        XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPP ") },
                       ["Old.Calculator!App", "New.Calculator!App"].compactMap(HvfGuestStartApps.launchCommand))
    }

    func testChooseAnAppFromTheSearchFieldWithoutAMouse() async throws {
        let session = makeSession(marker: true)
        let suite = "app-pin-key-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let f = try HvfRuntimeSessionStoreFixture(); defer { f.clean() }
        session.config.libraryContext = HvfLibraryLaunchContext(config: f.config(), rootURL: f.root)
        let display = HvfDisplayWindowState(session: session, pinDefaults: defaults)
        XCTAssertTrue(display.startApps.refresh())
        let question = try XCTUnwrap(sent().last)
        let rows = ["Calendar", "Calculator"].map { name in
            [name, "Demo.\(name)!App"].map { Data($0.utf8).base64EncodedString() }.joined(separator: "|")
        }
        try log(["BVAGENT CMD \(question) exit=0"] + rows + ["BVAGENT END \(question)"], session)
        display.startApps.poll()
        let host = NSHostingView(rootView: HvfGuestStartAppsPanel(apps: display.startApps) { display.perform(.startApp($0)) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 500), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        await FirstRunOptionalRecoveryFixture.settle(host)
        let field = try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).first { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        func press(_ key: Selector) {
            _ = field.delegate?.control?(field, textView: editor, doCommandBy: key)
        }
        editor.string = "cal"
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertFalse(sent().contains { $0.hasPrefix("STARTAPP ") }, "Don't guess between matches")
        press(#selector(NSResponder.moveDown(_:)))
        press(#selector(NSResponder.moveDown(_:)))
        let pin = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "p", charactersIgnoringModifiers: "p",
            isARepeat: false, keyCode: 35))
        for first in ["Calendar", "Calculator"] {
            await FirstRunOptionalRecoveryFixture.settle(host)
            XCTAssertTrue(host.performKeyEquivalent(with: pin) || window.performKeyEquivalent(with: pin))
            XCTAssertEqual(display.startApps.menuApps.first?.name, first)
            XCTAssertFalse(sent().contains { $0.hasPrefix("STARTAPP ") })
        }
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPP ") }, [try XCTUnwrap(HvfGuestStartApps.launchCommand("Demo.Calendar!App"))])
    }

    func testAllAppsKeyboardSelectionFollowsAppIDOnlyWithinTheSameBoot() async throws {
        let session = makeSession(marker: true)
        let display = HvfDisplayWindowState(session: session)
        let calculator = HvfGuestStartApp(name: "Calculator", appID: "Demo.Calculator")
        let calendar = HvfGuestStartApp(name: "Calendar", appID: "Demo.Calendar")
        XCTAssertTrue(display.startApps.refresh())
        try answerApps(display, apps: [calculator, calendar])
        let host = NSHostingView(rootView: HvfGuestStartAppsPanel(apps: display.startApps) { display.perform(.startApp($0)) }
            .environment(\.hvfCloseSheet, {}))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 500), styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        await FirstRunOptionalRecoveryFixture.settle(host)
        let field = try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).first)
        let editor = NSTextView()
        editor.string = "cal"
        func press(_ key: Selector) {
            _ = field.delegate?.control?(field, textView: editor, doCommandBy: key)
        }
        let announce = HvfNoticeAnnouncement.post
        defer { HvfNoticeAnnouncement.post = announce }
        HvfNoticeAnnouncement.post = { _ in }
        let down = #selector(NSResponder.moveDown(_:)), enter = #selector(NSResponder.insertNewline(_:))
        press(down)
        press(down)
        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        session.handle(.ready(host: "WIN startapps", tMs: 2))
        session.handle(.serviceStart(tMs: 3))
        XCTAssertTrue(display.startApps.refresh())
        try answerApps(display, apps: [calculator, calendar])
        await FirstRunOptionalRecoveryFixture.settle(host)
        press(enter)
        XCTAssertFalse(sent().contains { $0.hasPrefix("STARTAPP ") }, "The previous boot's selection must not return")

        press(down)
        press(down)
        let renamed = HvfGuestStartApp(name: "Calendar Pro", appID: "DEMO.CALENDAR")
        XCTAssertTrue(display.startApps.refresh())
        try answerApps(display, apps: [calculator, renamed])
        await FirstRunOptionalRecoveryFixture.settle(host)
        press(enter)
        let launch = try XCTUnwrap(HvfGuestStartApps.launchCommand(renamed.appID))
        XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPP ") }, [launch])

        let replacement = HvfGuestStartApp(name: renamed.name, appID: "Other.Calendar")
        XCTAssertTrue(display.startApps.refresh())
        try answerApps(display, apps: [replacement])
        await FirstRunOptionalRecoveryFixture.settle(host)
        press(enter)
        XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPP ") }, [launch], "Don't switch to a same-name replacement")
        editor.string = "calendar"
        press(enter)
        XCTAssertEqual(sent().filter { $0.hasPrefix("STARTAPP ") }, [launch, try XCTUnwrap(HvfGuestStartApps.launchCommand(replacement.appID))])
    }

    func testTheMenuOpensTheAllAppsSheet() {
        let display = HvfDisplayWindowState(session: makeSession())
        display.perform(.allApps)
        XCTAssertEqual(display.sheet, .allApps)
    }

    private func answerApps(_ display: HvfDisplayWindowState, id: String = "Demo.Calculator!App") throws {
        try answerApps(display, apps: [HvfGuestStartApp(name: "Calculator", appID: id)])
    }

    private func answerApps(_ display: HvfDisplayWindowState, apps: [HvfGuestStartApp]) throws {
        let question = try XCTUnwrap(sent().last { $0.hasPrefix("STARTAPPS ") })
        let rows = apps.map { app in
            [app.name, app.appID].map { Data($0.utf8).base64EncodedString() }.joined(separator: "|")
        }
        try log(["BVAGENT CMD \(question) exit=0"] + rows + ["BVAGENT END \(question)"], display.session)
        display.startApps.poll()
    }

    private var ctlPath = ""

    private func makeSession(marker: Bool = false) -> HvfEngineSession {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bridgevm-startapps-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let config = HvfEngineConfig(targetDiskPath: root.appendingPathComponent("disk").path,
            uefiVarsPath: root.appendingPathComponent("vars").path, evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("agent.ctl").path)
        ctlPath = config.ctlFilePath
        let session = HvfEngineSession(config: config, repoRoot: root) { _ in false }
        if marker {
            session.handle(.ready(host: "WIN v3-share2 putdata bigfile startapps agent=0123456789abcdef", tMs: 1))
            session.serviceStarted = true
        }
        return session
    }

    private func sent() -> [String] {
        ((try? String(contentsOfFile: ctlPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func log(_ lines: [String], _ session: HvfEngineSession) throws {
        let url = URL(fileURLWithPath: session.config.evidenceDir).appendingPathComponent("run.log")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
    }
}
#endif
