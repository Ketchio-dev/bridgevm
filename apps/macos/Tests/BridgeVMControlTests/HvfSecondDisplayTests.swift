#if canImport(AppKit)
import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// The second display (HvfSecondDisplay.swift): its launch option, its places in the pointer grammar, its size
/// requests, and a drag that goes from one display's window to the other's.
@MainActor
final class HvfSecondDisplayTests: XCTestCase {
    private typealias Encoding = HvfPointerInputEncoding
    private static let windowName = "BridgeVM second display test \(getpid())"

    override func setUp() async throws { HvfDisplayWindowPlacement.experimentalName = Self.windowName }

    override func tearDown() async throws {
        for name in [Self.windowName, Self.windowName + " second"] {
            NSWindow.removeFrame(usingName: name)
            UserDefaults.standard.removeObject(forKey: name + " full screen")
        }
    }

    /// A session whose agent route is ready, as in HvfPointerPressOutcomeTests; `sent` lists the pointer actions.
    private func withSession(negotiated: Bool = true, ready: String = "BVAGENT READY host=test display2 appwindows t=1\n", caps: String = "",
                             _ body: @MainActor (HvfEngineSession, () throws -> [String], URL) throws -> Void) throws {
        let active = HvfAppWindowsNoticePanel.appIsActive
        HvfAppWindowsNoticePanel.appIsActive = { false }
        defer { HvfAppWindowsNoticePanel.appIsActive = active }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let control = root.appendingPathComponent("agent.ctl"), log = root.appendingPathComponent("run.log")
        var config = HvfEngineConfig(targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true, ctlFilePath: control.path)
        config.virtioGpu2d = true
        config.secondDisplay = true
        try "\(ready)BVAGENT SERVICE start t=2\n".write(to: log, atomically: true, encoding: .utf8)
        let session = HvfEngineSession(config: config, repoRoot: root) { _ in true }
        XCTAssertTrue(session.attachToRunningVM())
        func lines() throws -> [String] { try String(contentsOf: control, encoding: .utf8).split(separator: "\n").map(String.init) }
        func say(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: log)
            try handle.seekToEnd(); try handle.write(contentsOf: Data(text.utf8)); try handle.close()
            session.poll()
        }
        if negotiated {
            session.beginOwnedInputBoot()
            session.poll()
            let command = try lines().last { $0.hasPrefix("INPUTCAPS") || $0.contains("INPUTCAPS") } ?? "missing"
            let id = command.split(separator: " ").last ?? "missing"
            try say("BVAGENT CMD \(command) exit=0\nBVINPUT_CAPS \(id) 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\n\(caps)BVAGENT END \(command)\n")
            session.poll()
        }
        // One request is on the wire at a time: each is answered before the list is read.
        var actions: [String] = []
        func sent() throws -> [String] {
            let before = actions.count
            for _ in 0..<20 {
                session.poll()
                let requests = try lines().filter { $0.hasPrefix("POINTERINPUT ") }
                guard requests.count > actions.count else { break }
                let fields = requests[actions.count].split(separator: " ").map(String.init)
                actions.append(String(decoding: try XCTUnwrap(Data(base64Encoded: fields[2])), as: UTF8.self))
                let command = requests[actions.count - 1]
                try say("BVAGENT CMD \(command) exit=0\nBVINPUT_INSERTED \(fields[1]) 1\nBVAGENT END \(command)\n")
            }
            return Array(actions.dropFirst(before))
        }
        try body(session, sent, root)
    }

    func testADragLetGoOnTheSecondDisplayReleasesTheVMMsMouse() throws {
        try withSession(negotiated: false) { session, _, root in
            let size = CGSize(width: 100, height: 100)
            let input = root.appendingPathComponent("input.ctl")
            func line() throws -> Substring? { try String(contentsOf: input, encoding: .utf8).split(separator: "\n").last }
            let pressed = session.sendPointerPress(location: CGPoint(x: 50, y: 50), viewSize: size, imageSize: size)
            XCTAssertTrue(pressed.hasPrefix("legacy-"), pressed)
            let press = try XCTUnwrap(line())
            session.sendPointerRelease(location: CGPoint(x: 10, y: 10), viewSize: size, imageSize: size, display: .second)
            XCTAssertEqual(try line().map(String.init), press.replacingOccurrences(of: "press", with: "release"))
        }
    }

    /// A resumed Windows starts the agent's service without a READY: the display still takes its size and the mouse.
    func testAResumedAgentStillTakesTheSecondDisplay() throws {
        try withSession(ready: "", caps: "| BVREADY TEST v3-share2 startapps dragout display2 appwindows\n") { session, _, _ in
            XCTAssertTrue(session.secondDisplay.available)
            XCTAssertTrue(session.guestStartApps && session.guestDragOut)
        }
    }

    func testAPlaceOnTheSecondDisplayIsOneOfTheSamePointerActions() {
        for (command, count) in [("press:2/12000x13000", 1), ("click:2/0x32767", 2), ("release:2/1x1:cs", 5),
                                 ("scrollunits:120,-120@2/5x6", 3), ("scroll:-1@2/5x6", 2)] {
            XCTAssertEqual(Encoding.eventCount(command), count, command)
        }
        for bad in ["press:3/1x1", "press:2/2/1x1", "press:2/", "wheel:2/1", "2/press:1x1", "press:2/1x99999"] {
            XCTAssertNil(Encoding.eventCount(bad), bad)
        }
        XCTAssertNil(HvfEngineSession.legacyPointerLine("press:2/1x1"), "the VMM's mouse cannot reach it")
        XCTAssertNil(HvfEngineSession.legacyPointerLine("scrollunits:120,0@2/1x1"))
        typealias Event = HvfOrderedInputQueue.Event
        XCTAssertNil(Event.pointer("scrollunits:120,0@1x1").absorbing(.pointer("scrollunits:120,0@2/1x1")))
        XCTAssertEqual(Event.pointer("scrollunits:120,0@2/1x1").absorbing(.pointer("scrollunits:120,0@2/3x3")),
                       .pointer("scrollunits:240,0@2/3x3"))
        var held = HvfPointerHeldState()
        held.sent(.pointer("press:2/5x6"))
        XCTAssertEqual(held.releases, [.pointer("release:2/5x6")], "a held button goes up where it went down")
    }

    func testOnlyTheTwoDimensionalDriverGetsASecondDisplay() throws {
        try withSession(negotiated: false) { session, _, _ in
            @MainActor func arguments(_ change: (inout HvfEngineConfig) -> Void) -> [String] {
                var config = session.config
                change(&config)
                return config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p")
            }
            XCTAssertTrue(arguments { _ in }.contains("--helper-second-display"))
            for change in [{ $0.secondDisplay = false }, { $0.virtioGpu2d = false }, { $0.virtioGpu3d = true }] as [(inout HvfEngineConfig) -> Void] {
                XCTAssertFalse(arguments(change).contains("--helper-second-display"))
            }
        }
    }

    func testTheSettingIsSavedAndLeavesTheKeyOutWhenOff() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        var saved = fixture.config(); saved.virtioDisplayDriverInstalled = true; fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertTrue(session.applySecondDisplayToggle(true) == (true, nil))
        XCTAssertTrue(session.config.usesSecondDisplay)
        XCTAssertEqual(library.latestConfiguration(for: saved).secondDisplayEnabled, true)
        XCTAssertTrue(session.applySecondDisplayToggle(false) == (false, nil))
        XCTAssertFalse(session.config.usesSecondDisplay)
        XCTAssertNil(library.latestConfiguration(for: saved).secondDisplayEnabled)
    }

    func testItsSizeGoesToTheDeviceAndThenToWindows() throws {
        try withSession { session, _, root in
            XCTAssertTrue(session.secondDisplay.available)
            let input = root.appendingPathComponent("input.ctl")
            if !FileManager.default.fileExists(atPath: input.path) { try Data().write(to: input) }
            session.secondDisplay.viewResized(to: CGSize(width: 1600, height: 1000), settled: true)
            XCTAssertTrue(try String(contentsOf: input, encoding: .utf8).contains("RESIZE2 1600x1000\n"))
            XCTAssertTrue(try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8).contains("DISPLAY2 1600 1000\n"))
            session.config.retinaResolution = true
            session.secondDisplay.viewResized(to: CGSize(width: 900, height: 600), scale: 2, settled: true)
            XCTAssertTrue(try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8).contains("DISPLAY2 1800 1200 200\n"))
            session.guestSecondDisplay = false
            XCTAssertFalse(session.secondDisplay.available, "an older agent, or Windows restarting")
        }
    }

    /// Windows had the display off its desktop, and only a window's size had the agent put it back. Drawn on during the
    /// boot, as seen live, it still needs one.
    func testTheDisplayGetsASizeAtEachAgentStartWithoutAWindow() throws {
        try withSession { session, _, root in
            let input = root.appendingPathComponent("input.ctl")
            if !FileManager.default.fileExists(atPath: input.path) { try Data().write(to: input) }
            @MainActor func sent() throws -> [String] { try control(session).filter { $0.hasPrefix("DISPLAY2 ") } }
            session.secondDisplay.poll()
            session.secondDisplay.poll()
            XCTAssertEqual(try sent(), ["DISPLAY2 1280 800"])
            XCTAssertTrue(try String(contentsOf: input, encoding: .utf8).contains("RESIZE2 1280x800\n"))
            XCTAssertNil(session.secondDisplay.window)
            try HvfFramebufferAvailabilityFixture.writeFrame(root.appendingPathComponent(HvfGuestDisplay.second.framebuffer))
            session.secondDisplay.poll()
            session.secondDisplay.windowsStarted()
            session.secondDisplay.poll()
            XCTAssertNil(session.secondDisplay.window)
            XCTAssertEqual(try sent(), ["DISPLAY2 1280 800", "DISPLAY2 1280 800"])
        }
    }

    func testClosedSecondDisplayDoesNotSizeTheNextRunBeforeItsFirstFrame() throws {
        try withSession(negotiated: false) { session, _, root in
            let display = session.secondDisplay
            let input = root.appendingPathComponent("input.ctl")
            if !FileManager.default.fileExists(atPath: input.path) { try Data().write(to: input) }
            session.config.retinaResolution = true
            display.viewResized(to: CGSize(width: 900, height: 600), scale: 2, settled: true)
            display.windowWillClose(Notification(name: NSWindow.willCloseNotification))
            session.poll()
            XCTAssertEqual(try control(session).last, "DISPLAY2 1800 1200 200", "closing leaves the running desktop alone")

            session.markStopped()
            try HvfRuntimePreparation.prepare(config: session.config)
            try "BVAGENT READY host=test display2 t=3\nBVAGENT SERVICE start t=4\n"
                .write(to: root.appendingPathComponent("run.log"), atomically: true, encoding: .utf8)
            XCTAssertTrue(session.attachToRunningVM())
            session.poll()
            XCTAssertFalse(display.drawn)
            XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "RESIZE2 1280x800\n")
            XCTAssertEqual(try control(session).filter { $0.hasPrefix("DISPLAY2 ") }, ["DISPLAY2 1280 800 100"])

            try HvfFramebufferAvailabilityFixture.writeFrame(root.appendingPathComponent(HvfGuestDisplay.second.framebuffer))
            session.poll()
            XCTAssertTrue(display.drawn)
            display.viewResized(to: CGSize(width: 900, height: 600), scale: 2, settled: true)
            XCTAssertEqual(try control(session).last, "DISPLAY2 1800 1200 200", "the reopened view sizes the display again")
        }
    }

    func testClosingBeforeToolsAdvertiseStillRequestsTheWindowlessSize() throws {
        try withSession(negotiated: false, ready: "") { session, _, root in
            try Data().write(to: root.appendingPathComponent("input.ctl"))
            let display = session.secondDisplay
            display.viewResized(to: CGSize(width: 1600, height: 900), settled: true)
            display.windowWillClose(Notification(name: NSWindow.willCloseNotification))
            try say("BVAGENT re-READY host=test display2 t=3\n", session, root)
            session.poll()
            XCTAssertEqual(try control(session).filter { $0.hasPrefix("DISPLAY2 ") }, ["DISPLAY2 1280 800"])
        }
    }

    func testClosingItsWindowKeepsTheFirstDisplaysSize() throws {
        try withSession(negotiated: false) { session, _, _ in
            session.displayViewResized(to: CGSize(width: 1280, height: 800), settled: true)
            let view = FBLayerView(session: session, display: .second)
            view.teardown()
            XCTAssertEqual(session.displayResize.view?.points, CGSize(width: 1280, height: 800))
        }
    }

    private func offscreenWindow(_ view: FBLayerView) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return window
    }

    /// Says it is visible, and counts the requests for full screen, without ever being shown.
    private final class UnshownWindow: NSWindow {
        var toggles = 0
        override var isVisible: Bool { true }
        override func toggleFullScreen(_ sender: Any?) { toggles += 1 }
    }

    private func unshownWindow(_ view: FBLayerView?) -> UnshownWindow {
        let window = UnshownWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.resizable],
                                   backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        if let view { window.contentView = view }
        return window
    }

    private func turn() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

    func testItsWindowReopensInFullScreenApartFromTheVMWindows() throws {
        try withSession { session, _, root in
            let display = session.secondDisplay
            defer { display.close() }
            let saved = NSRect(x: 60, y: 120, width: 700, height: 500), full = NSRect(x: 0, y: 0, width: 1000, height: 700)
            // As an earlier BridgeVM left it: AppKit's autosaved frame, and no full-screen flag.
            let earlier = unshownWindow(FBLayerView(session: session, display: .second))
            earlier.setFrame(saved, display: false)
            earlier.saveFrame(usingName: Self.windowName + " second")
            (earlier.contentView as? FBLayerView)?.teardown()
            try HvfFramebufferAvailabilityFixture.writeFrame(root.appendingPathComponent(HvfGuestDisplay.second.framebuffer))
            display.poll()

            let first = try XCTUnwrap(display.windowToShow(makeWindow: unshownWindow) as? UnshownWindow)
            XCTAssertEqual(first.frame, saved)
            turn()
            XCTAssertEqual(first.toggles, 0, "never left in full screen")
            let center = NotificationCenter.default
            center.post(name: NSWindow.willEnterFullScreenNotification, object: first)
            first.setFrame(full, display: false)
            center.post(name: NSWindow.didEnterFullScreenNotification, object: first)
            display.close()

            let second = try XCTUnwrap(display.windowToShow(makeWindow: unshownWindow) as? UnshownWindow)
            XCTAssertEqual(second.frame, saved, "its own frame, for when it leaves full screen")
            turn()
            XCTAssertEqual(second.toggles, 1)
            XCTAssertTrue(display.windowToShow(makeWindow: unshownWindow) === second)
            turn()
            XCTAssertEqual(second.toggles, 1, "asked for again while open, it stays as it is")
            let vmWindow = HvfDisplayWindowPlacement(config: session.config)
            XCTAssertFalse(vmWindow.fullScreen)
            XCTAssertNil(UserDefaults.standard.object(forKey: "NSWindow Frame " + vmWindow.frameName))

            center.post(name: NSWindow.willEnterFullScreenNotification, object: second)
            center.post(name: NSWindow.didEnterFullScreenNotification, object: second)
            center.post(name: NSWindow.didExitFullScreenNotification, object: second)
            display.close()
            let third = try XCTUnwrap(display.windowToShow(makeWindow: unshownWindow) as? UnshownWindow)
            turn()
            XCTAssertEqual(third.toggles, 0, "left full screen before it closed")
            third.setFrame(saved.offsetBy(dx: 40, dy: 30), display: false)
            display.close()
            XCTAssertEqual(display.windowToShow(makeWindow: unshownWindow)?.frame, saved.offsetBy(dx: 40, dy: 30))
        }
    }

    /// macOS can refuse full screen to a window while another is on its way there.
    func testItsFullScreenWaitsForTheVMWindows() throws {
        try withSession { session, _, root in
            let display = session.secondDisplay
            defer { display.close() }
            try HvfFramebufferAvailabilityFixture.writeFrame(root.appendingPathComponent(HvfGuestDisplay.second.framebuffer))
            display.poll()
            for refused in [false, true] {
                let vm = HvfDisplayWindowPlacement(config: session.config), vmWindow = unshownWindow(nil)
                UserDefaults.standard.set(true, forKey: vm.fullScreenKey)
                UserDefaults.standard.set(true, forKey: Self.windowName + " second full screen")
                display.vmWindowPlacement = { vm }
                vm.reenterFullScreen(vmWindow)
                let second = try XCTUnwrap(display.windowToShow(makeWindow: unshownWindow) as? UnshownWindow)
                turn()
                XCTAssertEqual([vmWindow.toggles, second.toggles], [1, 0])
                vm.willEnterFullScreen()
                turn()
                XCTAssertEqual(second.toggles, 0)
                if refused { vm.didExitFullScreen(vmWindow) } else { vm.didEnterFullScreen() }
                turn()
                XCTAssertEqual(second.toggles, 1)
                display.close()
            }
        }
    }

    func testPauseCoversOnlyWhileInputIsHeldAndReopensPaused() throws {
        try withSession { session, _, root in
            let display = session.secondDisplay
            try HvfFramebufferAvailabilityFixture.writeFrame(root.appendingPathComponent(HvfGuestDisplay.second.framebuffer))
            display.poll()
            let window = try XCTUnwrap(display.windowToShow(makeWindow: offscreenWindow))
            defer { display.close() }
            let view = try XCTUnwrap(window.contentView as? FBLayerView)
            view.stopDisplayLink()
            XCTAssertTrue(window.firstResponder === view)
            XCTAssertTrue(display.frameSource.wholeView === view)
            let center = CGPoint(x: 400, y: 300)
            XCTAssertTrue(view.hitTest(center) === view)
            XCTAssertEqual(session.requestPause(), .requested)
            session.pauseReported("BVPAUSE paused")
            let overlay = try XCTUnwrap(view.subviews.first { $0 is NSHostingView<HvfPausedDisplayOverlay> })
            overlay.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(overlay.fittingSize.height, 0)
            XCTAssertFalse(view.hitTest(center) === view)
            XCTAssertGreaterThan(try XCTUnwrap(overlay.layer).zPosition, view.guestCursor.spriteClip.zPosition, "over Windows' pointer")
            XCTAssertTrue(window.firstResponder === view)
            window.setContentSize(CGSize(width: 900, height: 700))
            XCTAssertEqual(overlay.frame, view.bounds)
            display.close()
            XCTAssertNil(overlay.superview)
            XCTAssertNil(display.frameSource.wholeView)

            let reopened = try XCTUnwrap(display.windowToShow(makeWindow: offscreenWindow))
            let next = try XCTUnwrap(reopened.contentView as? FBLayerView)
            next.stopDisplayLink()
            let resume = try XCTUnwrap(next.subviews.first { $0 is NSHostingView<HvfPausedDisplayOverlay> })
            XCTAssertTrue(reopened.makeFirstResponder(resume), "the keyboard on Resume")
            XCTAssertEqual(session.requestResume(), .requested)
            XCTAssertTrue(resume.superview === next, "wait for the guest's acknowledgement")
            session.pauseReported("BVPAUSE resumed")
            XCTAssertNil(resume.superview)
            XCTAssertTrue(next.hitTest(center) === next)
            XCTAssertTrue(reopened.firstResponder === next)
        }
    }

    func testItsWindowNeedsAPictureAndNotTheAgent() throws {
        try withSession(negotiated: false) { session, _, root in
            session.serviceStarted = false // the sign-in screen: Guest Tools start after it
            XCTAssertNil(session.secondDisplay.windowToShow(makeWindow: offscreenWindow))
            XCTAssertNil(session.secondDisplay.window)
            let frames = root.appendingPathComponent(HvfGuestDisplay.second.framebuffer)
            try HvfFramebufferAvailabilityFixture.writeFrame(frames, sequence: 0)
            session.secondDisplay.poll()
            XCTAssertFalse(session.secondDisplay.drawn, "the VM made the file, and Windows has not drawn yet")
            try HvfFramebufferAvailabilityFixture.writeFrame(frames)
            session.secondDisplay.poll()
            XCTAssertTrue(session.secondDisplay.drawn)
            XCTAssertNotNil(session.secondDisplay.windowToShow(makeWindow: offscreenWindow))
            XCTAssertNotNil(session.secondDisplay.window)
            session.secondDisplay.windowsStopped()
            XCTAssertNil(session.secondDisplay.window)
            XCTAssertFalse(session.secondDisplay.drawn)
        }
    }

    /// Windows first draws on the second display while the VM window is off screen (a minimized one is not visible either).
    private func withFirstFrameWhileHidden(_ body: @MainActor (HvfEngineSession, NSWindow, URL) throws -> Void) throws {
        _ = NSApplication.shared
        try withSession(negotiated: false) { session, _, root in
            let state = try XCTUnwrap(HvfDisplayWindowController.present(session: session, title: Self.windowName))
            let vmWindow = try XCTUnwrap(state.window)
            defer { vmWindow.close() }
            vmWindow.orderOut(nil)
            XCTAssertFalse(HvfDisplayWindowController.hasVisibleDisplay(for: session))
            try HvfFramebufferAvailabilityFixture.writeFrame(root.appendingPathComponent(HvfGuestDisplay.second.framebuffer))
            session.poll()
            XCTAssertTrue(session.secondDisplay.drawn)
            XCTAssertNil(session.secondDisplay.window, "not on its own while the VM window is hidden")
            try body(session, vmWindow, root)
        }
    }

    /// The sign-in screen can be on the second display: missed while the VM window was hidden, it stayed out of sight.
    func testAFirstFrameWhileTheVMWindowIsHiddenOpensItsWindowOnceTheVMWindowIsBack() throws {
        try withFirstFrameWhileHidden { session, vmWindow, _ in
            vmWindow.orderFront(nil)
            session.poll()
            let window = try XCTUnwrap(session.secondDisplay.window)
            XCTAssertTrue(window.isVisible)
            window.close()
            session.poll()
            vmWindow.orderOut(nil)
            session.poll()
            vmWindow.orderFront(nil)
            session.poll()
            XCTAssertNil(session.secondDisplay.window, "closed by the user, it stays closed")
        }
    }

    func testShownFromTheMenuWhileTheVMWindowIsHiddenItDoesNotOpenAgainByItself() throws {
        try withFirstFrameWhileHidden { session, vmWindow, _ in
            session.secondDisplay.show() // Show Second Display
            let window = try XCTUnwrap(session.secondDisplay.window)
            XCTAssertTrue(window.isVisible)
            window.close()
            vmWindow.orderFront(nil)
            session.poll()
            XCTAssertNil(session.secondDisplay.window)
        }
    }

    func testAMissedFirstFrameWaitsForAppWindowsToEnd() throws {
        try withFirstFrameWhileHidden { session, vmWindow, root in
            let controller = try makeController(session, root, factory: FakeFactory(), second: nil)
            XCTAssertTrue(controller.enter())
            defer { controller.leave() }
            vmWindow.orderFront(nil)
            session.poll()
            XCTAssertNil(session.secondDisplay.window, "App Windows shows its windows on their own")
            controller.leave()
            session.poll()
            XCTAssertEqual(session.secondDisplay.window?.isVisible, true)
        }
    }

    func testAMissedFirstFrameIsForgottenWhenWindowsStops() throws {
        try withFirstFrameWhileHidden { session, vmWindow, root in
            session.markStopped()
            vmWindow.orderFront(nil)
            session.secondDisplay.poll()
            XCTAssertNil(session.secondDisplay.window)

            try HvfRuntimePreparation.prepare(config: session.config)
            try "BVAGENT READY host=test display2 t=3\nBVAGENT SERVICE start t=4\n"
                .write(to: root.appendingPathComponent("run.log"), atomically: true, encoding: .utf8)
            XCTAssertTrue(session.attachToRunningVM())
            session.poll()
            XCTAssertNil(session.secondDisplay.window, "the next run has not drawn yet")
            try HvfFramebufferAvailabilityFixture.writeFrame(root.appendingPathComponent(HvfGuestDisplay.second.framebuffer))
            session.poll()
            XCTAssertEqual(session.secondDisplay.window?.isVisible, true)
        }
    }

    func testADragGoesOnInTheOtherDisplaysWindowAndEndsThere() throws {
        try withSession { session, sent, root in
            for display in [HvfGuestDisplay.first, .second] {
                try HvfFramebufferAvailabilityFixture.writeFrame(root.appendingPathComponent(display.framebuffer))
            }
            let size = CGSize(width: 800, height: 600)
            @MainActor func window(_ display: HvfGuestDisplay, x: CGFloat) -> (NSWindow, FBLayerView) {
                let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: x, y: 100), size: size), styleMask: .borderless,
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let view = FBLayerView(session: session, display: display)
                window.contentView = view
                view.stopDisplayLink()
                view.refreshFrame(at: 0)
                XCTAssertTrue(view.guestInputAvailable)
                return (window, view)
            }
            let (firstWindow, first) = window(.first, x: 100), (secondWindow, second) = window(.second, x: 1000)
            defer { first.teardown(); second.teardown(); firstWindow.close(); secondWindow.close() }
            first.windowNumberAt = { $0.x < 1000 ? firstWindow.windowNumber : secondWindow.windowNumber }
            @MainActor func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 300), modifierFlags: [], timestamp: 0,
                                                 windowNumber: firstWindow.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            first.mouseDown(with: try event(.leftMouseDown, 400))
            first.mouseDragged(with: try event(.leftMouseDragged, 1300)) // 1400 on the screen: 400 into the second window
            _ = second.refreshFrame(at: 0)
            first.mouseUp(with: try event(.leftMouseUp, 1300))
            let actions = try sent()
            XCTAssertEqual(actions.first, "press:16384x16384")
            XCTAssertEqual(actions.last, "release:2/16384x16384")
            XCTAssertFalse(actions.dropFirst().contains { !$0.contains(":2/") }, "\(actions)")

            // Cross back and release before the other display gets its next tick.
            first.mouseDown(with: try event(.leftMouseDown, 400))
            first.mouseDragged(with: try event(.leftMouseDragged, 1300))
            first.mouseUp(with: try event(.leftMouseUp, 400))
            second.refreshFrame(at: 1)
            XCTAssertEqual(try sent(), ["press:16384x16384", "release:16384x16384"])
        }
    }

    // MARK: App Windows on both displays

    private typealias FakeFactory = HvfAppWindowsRig.FakeFactory

    private static let mainScreen = CGRect(x: 0, y: 0, width: 1440, height: 875)
    /// The Mac's other screen is left of the main one; Windows has its second display right of the first.
    private static let leftScreen = CGRect(x: -1920, y: 0, width: 1920, height: 1055)

    private func makeController(_ session: HvfEngineSession, _ root: URL, factory: FakeFactory, second: CGRect?,
                                withNotices: Bool = false) throws -> HvfAppWindowsController {
        let input = root.appendingPathComponent("input.ctl")
        if !FileManager.default.fileExists(atPath: input.path) { try Data().write(to: input) }
        func desktop(_ frame: CGRect) -> HvfAppWindowsDesktop { .init(visibleFrame: frame, backingScale: 1, retina: nil) }
        let controller = HvfAppWindowsController(session: session, factory: factory, desktop: desktop(Self.mainScreen)) { _, hid in
            if withNotices { hid() }
        }
        controller.secondDesktop = { second.map(desktop) }
        return controller
    }

    private func enter(_ session: HvfEngineSession, _ root: URL, factory: FakeFactory, second: CGRect?) throws -> HvfAppWindowsController {
        let controller = try makeController(session, root, factory: factory, second: second, withNotices: true)
        XCTAssertTrue(controller.enter())
        return controller
    }

    private func say(_ text: String, _ session: HvfEngineSession, _ root: URL) throws {
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("run.log"))
        try handle.seekToEnd(); try handle.write(contentsOf: Data(text.utf8)); try handle.close()
        session.poll()
    }

    /// Notepad on Windows' second display, right of the first, and Mail on the first.
    private func list(_ session: HvfEngineSession, _ root: URL) throws {
        let list = try XCTUnwrap(control(session).last { $0.hasPrefix("WINLIST ") })
        func title(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
        try say("BVAGENT \(list) WIN 42 7 1540 100 640 480 \(title("Notepad")) d2=1440,0,1920,1055\n"
            + "BVAGENT \(list) WIN 43 7 10 20 300 200 \(title("Mail"))\nBVAGENT \(list) WINEND\n", session, root)
    }

    private func control(_ session: HvfEngineSession) throws -> [String] {
        try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    /// SERVICE without READY: remembered App Windows starts before the agent answers INPUTCAPS.
    private func resume(_ controller: HvfAppWindowsController, _ session: HvfEngineSession) throws -> String {
        session.appWindowsPending = controller
        session.beginOwnedInputBoot()
        session.poll()
        XCTAssertTrue(session.appWindows === controller)
        XCTAssertNil(controller.second)
        let command = try XCTUnwrap(control(session).last { $0.hasPrefix("INPUTCAPS ") })
        let id = try XCTUnwrap(command.split(separator: " ").last)
        return "BVAGENT CMD \(command) exit=0\nBVINPUT_CAPS \(id) 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\n"
            + "| BVREADY TEST v3-share2 display2 appwindows\nBVAGENT END \(command)\n"
    }

    func testRememberedAppWindowsAdoptsTheSecondDisplayWhenInputCapsArrives() throws {
        try withSession(negotiated: false, ready: "") { session, _, root in
            let factory = FakeFactory()
            let controller = try makeController(session, root, factory: factory, second: Self.leftScreen)
            session.secondDisplay.viewResized(to: CGSize(width: 1280, height: 720), settled: true)
            let reply = try resume(controller, session)
            defer { controller.leave() }
            try list(session, root)
            let notepad = try XCTUnwrap(factory.window("42"))
            XCTAssertEqual(notepad.window.display, .first)
            try say(reply, session, root)
            XCTAssertTrue(session.secondDisplay.available)
            XCTAssertEqual(notepad.window.display.framebuffer, "display2.fb")
            XCTAssertEqual(notepad.crop, CGRect(x: 100, y: 100, width: 640, height: 480))
            XCTAssertEqual(notepad.frame, CGRect(x: -1820, y: 475, width: 640, height: 480))
            XCTAssertEqual(factory.window("43")?.window.display, .first)
            try say(reply, session, root)
            XCTAssertEqual(factory.made.count, 2)
            XCTAssertEqual(notepad.updates, 1)
            XCTAssertEqual(try control(session).filter { $0.hasPrefix("DISPLAY2 ") }, ["DISPLAY2 1920 1055"])
            controller.leave()
            XCTAssertEqual(try control(session).last { $0.hasPrefix("DISPLAY2 ") }, "DISPLAY2 1280 720")
            XCTAssertNil(session.secondDisplay.place)
            XCTAssertNil(session.secondDisplay.window)
        }
    }

    func testNormalEntryRoutesToTheSecondDisplayOnceListed() throws {
        try withSession(negotiated: false) { session, _, root in
            let factory = FakeFactory()
            let controller = try makeController(session, root, factory: factory, second: Self.leftScreen)
            XCTAssertTrue(controller.enter())
            defer { controller.leave() }
            let left = CGPoint(x: -960, y: 500)
            XCTAssertNil(controller.pointer(at: left, from: .first))
            try list(session, root)
            XCTAssertEqual(controller.pointer(at: left, from: .first)?.display, .second)
            XCTAssertEqual(factory.window("42")?.window.display, .second)
        }
    }

    func testAppWindowsDoesNotRouteToAnAdvertisedButMissingDisplay() throws {
        try withSession(negotiated: false, ready: "") { session, _, root in
            let factory = FakeFactory()
            let controller = try makeController(session, root, factory: factory, second: Self.leftScreen)
            let reply = try resume(controller, session)
            defer { controller.leave() }
            let list = try XCTUnwrap(control(session).last { $0.hasPrefix("WINLIST ") })
            try say("BVAGENT \(list) WIN 43 7 10 20 300 200 TWFpbA==\nBVAGENT \(list) WINEND\n" + reply, session, root)
            XCTAssertTrue(try control(session).contains("DISPLAY2 1920 1055"))
            try say("BVAGENT DISPLAY2 1920 1055 -> ERR DISPLAY2 none\n", session, root)
            XCTAssertNil(session.secondDisplay.place)
            let away = CGRect(x: -1000, y: 300, width: 300, height: 200)
            XCTAssertNil(controller.pointer(at: CGPoint(x: away.midX, y: away.midY), from: .first))
            try XCTUnwrap(factory.window("43")).act(.moved(away))
            XCTAssertEqual(try control(session).last, "WINBOUNDS 43 0 375 300 200")
        }
    }

    func testAppWindowsUsesTheMoveInTheCapsBatchBeforeChangingFramebuffers() throws {
        try withSession(negotiated: false, ready: "") { session, _, root in
            let factory = FakeFactory()
            let controller = try makeController(session, root, factory: factory, second: Self.leftScreen)
            let reply = try resume(controller, session)
            defer { controller.leave() }
            try list(session, root)
            let notepad = try XCTUnwrap(factory.window("42"))
            try say(reply + "BVAGENT WINCHANGED at=1 move=43,30,40,300,200\n"
                + "BVAGENT WINCHANGED at=2 move=42,100,95,640,480\n", session, root)
            XCTAssertEqual(factory.window("43")?.crop, CGRect(x: 30, y: 40, width: 300, height: 200))
            XCTAssertEqual(notepad.window.display, .first)
            XCTAssertEqual(notepad.crop, CGRect(x: 100, y: 95, width: 640, height: 480))
            XCTAssertEqual(notepad.updates, 1, "no intermediate switch to display2.fb and back")
            XCTAssertEqual(controller.pointer(at: CGPoint(x: -960, y: 500), from: .first)?.display, .second)
        }
    }

    func testLeavingRememberedAppWindowsRestoresTheWindowlessDisplayFallback() throws {
        try withSession(negotiated: false, ready: "") { session, _, root in
            let factory = FakeFactory()
            let controller = try makeController(session, root, factory: factory, second: nil) // one Mac screen
            XCTAssertNil(session.secondDisplay.resize.view)
            let reply = try resume(controller, session)
            try list(session, root)
            try say(reply, session, root)
            let notepad = try XCTUnwrap(factory.window("42"))
            XCTAssertEqual(notepad.window.display, .second)
            XCTAssertEqual(notepad.frame, CGRect(x: 100, y: 295, width: 640, height: 480))
            XCTAssertEqual(controller.pointer(at: notepad.frame.origin, from: .second)?.display, .second)
            controller.leave()
            session.poll()
            XCTAssertNil(session.secondDisplay.resize.view)
            XCTAssertNil(session.secondDisplay.window)
            XCTAssertEqual(try control(session).filter { $0.hasPrefix("DISPLAY2 ") }, ["DISPLAY2 1440 875", "DISPLAY2 1280 800"])
        }
    }

    func testOlderToolsAndLeavingBeforeDisplaySupportArrivesKeepTheVMDisplaySize() throws {
        try withSession(negotiated: false, ready: "BVAGENT READY host=test appwindows t=1\n") { session, _, root in
            let size = CGSize(width: 1280, height: 720)
            session.secondDisplay.viewResized(to: size, settled: true)
            let controller = try makeController(session, root, factory: FakeFactory(), second: Self.leftScreen)
            XCTAssertTrue(controller.enter())
            try list(session, root)
            XCTAssertNil(controller.second)
            XCTAssertFalse(try control(session).contains { $0.hasPrefix("DISPLAY2 ") })
            controller.leave()
            try say("BVAGENT re-READY host=test display2 appwindows t=3\n", session, root)
            XCTAssertTrue(session.secondDisplay.available)
            XCTAssertNil(session.appWindows)
            XCTAssertEqual(session.secondDisplay.resize.view?.points, size)
            XCTAssertEqual(try control(session).filter { $0.hasPrefix("DISPLAY2 ") }, ["DISPLAY2 1280 720"])
        }
    }

    func testAppWindowsPutsEachWindowOnTheMacDisplayOfItsWindowsDisplay() throws {
        try withSession(negotiated: false) { session, _, root in
            let factory = FakeFactory()
            let controller = try enter(session, root, factory: factory, second: Self.leftScreen)
            defer { controller.leave() }
            XCTAssertTrue(try String(contentsOf: root.appendingPathComponent("input.ctl"), encoding: .utf8).contains("RESIZE2 1920x1055\n"))
            try list(session, root)
            let notepad = try XCTUnwrap(factory.made.first { $0.window.id == "42" })
            let mail = try XCTUnwrap(factory.made.first { $0.window.id == "43" })
            XCTAssertEqual(notepad.window.display, .second)
            XCTAssertEqual(notepad.frame, CGRect(x: -1820, y: 475, width: 640, height: 480))
            XCTAssertEqual(notepad.crop, CGRect(x: 100, y: 100, width: 640, height: 480), "in that display's own picture")
            XCTAssertEqual([mail.window.display == .first, mail.frame.minX == 10], [true, true])

            notepad.act(.moved(notepad.frame.offsetBy(dx: 50, dy: 0)))
            XCTAssertEqual(try control(session).last, "WINBOUNDS 42 1590 100 640 480", "on the same display")
            mail.act(.moved(CGRect(x: -1000, y: 300, width: 300, height: 200)))
            XCTAssertEqual(try control(session).last, "WINBOUNDS 43 2360 555 300 200", "taken to the other one, it stays there")
            notepad.act(.moved(CGRect(x: 200, y: 300, width: 640, height: 480)))
            XCTAssertEqual(try control(session).last, "WINBOUNDS 42 200 95 640 480", "and back to the first")

            try say("BVAGENT WINCHANGED at=1 move=42,1000,95,640,480\n", session, root) // 440 of 640 on the first
            XCTAssertEqual(notepad.window.display, .first)
            XCTAssertEqual(notepad.frame, CGRect(x: 1000, y: 300, width: 640, height: 480))
            XCTAssertEqual(factory.made.count, 2, "moved, not made again: a drag goes on")

            @MainActor func lists() throws -> Int { try control(session).filter { $0.hasPrefix("WINLIST ") }.count }
            let before = try lists()
            try say("| BVDISPLAY2 target=1920x1055 result=0 at=1440,0,1920x1055\n", session, root)
            XCTAssertEqual(try lists(), before + 1, "its place on Windows' desktop may have changed")
        }
    }

    func testOneMacDisplayShowsTheWindowsOfBoth() throws {
        try withSession(negotiated: false) { session, _, root in
            session.secondDisplay.viewResized(to: CGSize(width: 1280, height: 720), settled: true)
            let factory = FakeFactory()
            let controller = try enter(session, root, factory: factory, second: nil)
            try list(session, root)
            let notepad = try XCTUnwrap(factory.made.first { $0.window.id == "42" })
            XCTAssertEqual(notepad.frame, CGRect(x: 100, y: 295, width: 640, height: 480))
            notepad.act(.moved(notepad.frame.offsetBy(dx: 0, dy: -10)))
            XCTAssertEqual(try control(session).last, "WINBOUNDS 42 1540 110 640 480", "it stays on its display")
            controller.leave()
            XCTAssertEqual(try control(session).last { $0.hasPrefix("DISPLAY2 ") }, "DISPLAY2 1280 720", "its window's size again")
        }
    }

    /// The guest can move the window before the second display has published a picture.
    func testAppWindowWaitsForItsNewDisplaysPictureBeforeAcceptingInput() throws {
        try withSession { session, sent, root in
            let controller = try enter(session, root, factory: FakeFactory(), second: Self.leftScreen)
            defer { controller.leave() }
            try list(session, root)
            let first = root.appendingPathComponent("display.fb"), second = root.appendingPathComponent("display2.fb")
            try HvfFramebufferAvailabilityFixture.writeFrame(first)
            let crop = CGRect(x: 0, y: 0, width: 1, height: 1)
            let view = FBLayerView(session: session, crop: crop)
            view.hostPointer = { nil }
            view.guestCursor.setCursor = { _ in }
            view.guestCursor.hideUntilMouseMoves = {}
            let frame = CGRect(x: -1010, y: 477, width: 100, height: 100)
            let window = NSWindow(contentRect: frame, styleMask: [], backing: .buffered, defer: true)
            window.contentView = view
            view.stopDisplayLink()
            defer { view.teardown(); window.contentView = nil }
            view.refreshFrame(at: 0)
            XCTAssertTrue(view.guestInputAvailable)
            let down = try HvfFramebufferAvailabilityFixture.mouse(.leftMouseDown)
            let up = try HvfFramebufferAvailabilityFixture.mouse(.leftMouseUp)
            view.mouseDown(with: down)
            XCTAssertEqual(try sent(), ["press:16384x16384"])
            view.show(display: .second)
            view.crop = crop
            view.visibleFrame = crop
            XCTAssertFalse(view.guestInputAvailable)
            XCTAssertNil(view.layer?.contents)
            view.mouseUp(with: up)
            XCTAssertEqual(try sent(), ["release:16384x16384"], "finish the held button on the original display")
            view.mouseDown(with: down); view.mouseUp(with: up)
            XCTAssertEqual(try sent(), [], "nothing sent to an unseen display")
            view.refreshFrame(at: 1)
            XCTAssertFalse(view.guestInputAvailable)
            for sequence: UInt64 in [2, 4] {
                try HvfFramebufferAvailabilityFixture.writeFrame(second, sequence: sequence)
                view.refreshFrame(at: Double(sequence))
                XCTAssertTrue(view.guestInputAvailable)
                view.mouseDown(with: down); view.mouseUp(with: up)
                let actions = try sent()
                XCTAssertEqual(actions.count, 2)
                XCTAssertTrue(actions.first?.hasPrefix("press:2/") == true && actions.last?.hasPrefix("release:2/") == true)
                if sequence == 2 {
                    try FileManager.default.removeItem(at: second)
                    view.refreshFrame(at: 3)
                    XCTAssertFalse(view.guestInputAvailable)
                    view.mouseDown(with: down); view.mouseUp(with: up)
                    XCTAssertEqual(try sent(), [])
                }
            }
        }
    }

    func testAppWindowHoverAfterPausedDragUsesTheCurrentDisplay() throws {
        try withSession { session, sent, root in
            let controller = try enter(session, root, factory: FakeFactory(), second: Self.leftScreen)
            defer { controller.leave() }
            try list(session, root)
            let frame = CGRect(x: 100, y: 300, width: 640, height: 480)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
            let view = FBLayerView(session: session, crop: CGRect(x: 100, y: 95, width: 640, height: 480))
            view.hostPointer = { nil }
            view.guestCursor.setCursor = { _ in }
            view.guestCursor.hideUntilMouseMoves = {}
            window.contentView = view
            view.stopDisplayLink()
            defer { view.teardown(); window.contentView = nil }
            try HvfFramebufferAvailabilityFixture.writeFrame(root.appendingPathComponent("display.fb"))
            view.refreshFrame(at: 0)
            view.show(NSImage(size: Self.mainScreen.size), guestSize: Self.mainScreen.size)
            func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            let home = CGPoint(x: 260, y: 170), away = CGPoint(x: -1060, y: 227.5)
            view.mouseDown(with: try event(.leftMouseDown, home))
            view.mouseDragged(with: try event(.leftMouseDragged, away))
            view.refreshFrame(at: 1)
            XCTAssertEqual(try sent(), ["press:8192x15166", "move:2/16384x16384"])
            XCTAssertEqual(session.requestPause(), .requested)
            session.pauseReported("BVPAUSE paused")
            XCTAssertEqual(session.requestResume(), .requested)
            session.pauseReported("BVPAUSE resumed")
            XCTAssertEqual(try sent(), ["release:2/16384x16384"])
            XCTAssertFalse(view.canDragOut)
            view.mouseUp(with: try event(.leftMouseUp, away))
            view.mouseMoved(with: try event(.mouseMoved, home))
            view.refreshFrame(at: 2)
            XCTAssertEqual(try sent(), ["move:8192x15166"])
        }
    }

    /// Windows has the second display on the right and the Mac has that screen on the left: the pointer still goes to
    /// what is under it on the Mac.
    func testAnAppWindowDraggedToTheOtherMacDisplayGoesThereInWindows() throws {
        try withSession { session, sent, root in
            for display in [HvfGuestDisplay.first, .second] {
                try HvfFramebufferAvailabilityFixture.writeFrame(root.appendingPathComponent(display.framebuffer))
            }
            let controller = try enter(session, root, factory: FakeFactory(), second: Self.leftScreen)
            defer { controller.leave() }
            try list(session, root)
            let frame = CGRect(x: 100, y: 300, width: 640, height: 480)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let view = FBLayerView(session: session, crop: CGRect(x: 0, y: 0, width: 640, height: 480))
            window.contentView = view
            view.stopDisplayLink()
            view.show(NSImage(size: Self.mainScreen.size), guestSize: Self.mainScreen.size)
            defer { view.teardown(); window.close() }
            XCTAssertTrue(view.guestInputAvailable)
            @MainActor func event(_ type: NSEvent.EventType, _ screen: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: screen.x - 100, y: screen.y - 300), modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 300, y: 700)))
            let end = CGPoint(x: -960, y: 527.5) // the middle of the left screen
            view.mouseDragged(with: try event(.leftMouseDragged, end))
            view.refreshFrame(at: 1)
            view.show(display: .second) // Windows moved the window there meanwhile
            let actions = try sent()
            XCTAssertTrue(actions.first?.hasPrefix("press:") == true && actions.first?.contains("2/") == false)
            XCTAssertEqual(Array(actions.dropFirst()), ["move:2/16384x16384"], "switching displays is not a mouse-up")
            view.refreshFrame(at: 2)
            let farther = CGPoint(x: -1440, y: 527.5)
            view.mouseDragged(with: try event(.leftMouseDragged, farther))
            view.refreshFrame(at: 3)
            view.mouseUp(with: try event(.leftMouseUp, farther))
            XCTAssertEqual(try sent(), ["move:2/8192x16384", "release:2/8192x16384"])
        }
    }
}
#endif
