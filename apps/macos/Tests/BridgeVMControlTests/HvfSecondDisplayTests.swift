#if canImport(AppKit)
import AppKit
import XCTest
@testable import BridgeVMControl

/// The second display (HvfSecondDisplay.swift): its launch option, its places in the pointer grammar, its size
/// requests, and a drag that goes from one display's window to the other's.
@MainActor
final class HvfSecondDisplayTests: XCTestCase {
    private typealias Encoding = HvfPointerInputEncoding

    /// A session whose agent route is ready, as in HvfPointerPressOutcomeTests; `sent` lists the pointer actions.
    private func withSession(negotiated: Bool = true, _ body: @MainActor (HvfEngineSession, () throws -> [String], URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let control = root.appendingPathComponent("agent.ctl"), log = root.appendingPathComponent("run.log")
        var config = HvfEngineConfig(targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true, ctlFilePath: control.path)
        config.virtioGpu2d = true
        config.secondDisplay = true
        try "BVAGENT READY host=test display2 appwindows t=1\nBVAGENT SERVICE start t=2\n".write(to: log, atomically: true, encoding: .utf8)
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
            try say("BVAGENT CMD \(command) exit=0\nBVINPUT_CAPS \(id) 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\nBVAGENT END \(command)\n")
            session.poll()
        }
        // One request is on the wire at a time: each is answered before the list is read.
        func sent() throws -> [String] {
            var actions: [String] = []
            for _ in 0..<20 {
                session.poll()
                let requests = try lines().filter { $0.hasPrefix("POINTERINPUT ") }
                guard requests.count > actions.count else { break }
                let fields = requests[actions.count].split(separator: " ").map(String.init)
                actions.append(String(decoding: try XCTUnwrap(Data(base64Encoded: fields[2])), as: UTF8.self))
                let command = requests[actions.count - 1]
                try say("BVAGENT CMD \(command) exit=0\nBVINPUT_INSERTED \(fields[1]) 1\nBVAGENT END \(command)\n")
            }
            return actions
        }
        try body(session, sent, root)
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
            XCTAssertFalse(HvfAppWindowsController.canEnter(session), "App Windows shows one desktop")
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

    func testClosingItsWindowKeepsTheFirstDisplaysSize() throws {
        try withSession(negotiated: false) { session, _, _ in
            session.displayViewResized(to: CGSize(width: 1280, height: 800), settled: true)
            let view = FBLayerView(session: session, display: .second)
            view.teardown()
            XCTAssertEqual(session.displayResize.view?.points, CGSize(width: 1280, height: 800))
        }
    }

    func testItsWindowNeedsAPictureAndNotTheAgent() throws {
        try withSession(negotiated: false) { session, _, root in
            session.serviceStarted = false // the sign-in screen: Guest Tools start after it
            session.secondDisplay.show()
            XCTAssertNil(session.secondDisplay.window)
            let frames = root.appendingPathComponent(HvfGuestDisplay.second.framebuffer)
            try HvfFramebufferAvailabilityFixture.writeFrame(frames, sequence: 0)
            session.secondDisplay.poll()
            XCTAssertFalse(session.secondDisplay.drawn, "the VM made the file, and Windows has not drawn yet")
            try HvfFramebufferAvailabilityFixture.writeFrame(frames)
            session.secondDisplay.poll()
            XCTAssertTrue(session.secondDisplay.drawn)
            session.secondDisplay.show()
            XCTAssertNotNil(session.secondDisplay.window)
            session.secondDisplay.windowsStopped()
            XCTAssertNil(session.secondDisplay.window)
            XCTAssertFalse(session.secondDisplay.drawn)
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
            func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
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
        }
    }
}
#endif
