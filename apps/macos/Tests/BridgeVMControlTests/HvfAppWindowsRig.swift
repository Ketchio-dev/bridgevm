import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import BridgeVMControl

/// A real session on temporary run.log/agent.ctl/input.ctl files with a fake window factory, for App Windows' tests.
@MainActor
enum HvfAppWindowsRig {
    final class FakeWindow: HvfAppMacWindow {
        var window: HvfAppWindow
        var frame: CGRect
        var crop: CGRect
        let owner: FakeWindow? // the window it is a child of
        var closed = false
        var behind: String? // the window it was last ordered behind
        var activations = 0
        var becomesKey = true // false: BridgeVM is not the active app
        var updates = 0
        var answers = 0
        let act: @MainActor (HvfAppWindowAction) -> Void
        init(window: HvfAppWindow, frame: CGRect, crop: CGRect, owner: FakeWindow?,
             act: @escaping @MainActor (HvfAppWindowAction) -> Void) {
            self.window = window; self.frame = frame; self.crop = crop; self.owner = owner; self.act = act
        }
        func update(_ window: HvfAppWindow, frame: CGRect, crop: CGRect) {
            self.window = window; self.frame = frame; self.crop = crop; updates += 1
        }
        func order(behind other: any HvfAppMacWindow) { behind = (other as? FakeWindow)?.window.id }
        func orderFront() {}
        func windowsAnswered() { answers += 1 }
        var icon: CGImage?
        func setIcon(_ icon: CGImage) { self.icon = icon }
        func activate() -> Bool { activations += 1; return becomesKey }
        func discardMarkedText() {}
        var onClose: () -> Void = {}
        func close() { closed = true; onClose() }
    }

    final class FakeFactory: HvfAppWindowFactory {
        var made: [FakeWindow] = []
        var opensInactive = false // BridgeVM is not the active app
        func makeWindow(for window: HvfAppWindow, frame: CGRect, crop: CGRect, owner: (any HvfAppMacWindow)?,
                        act: @escaping @MainActor (HvfAppWindowAction) -> Void) -> any HvfAppMacWindow {
            let fake = FakeWindow(window: window, frame: frame, crop: crop, owner: owner as? FakeWindow, act: act)
            fake.becomesKey = !opensInactive
            made.append(fake)
            return fake
        }
        func window(_ id: String) -> FakeWindow? { made.last { $0.window.id == id } }
    }

    /// What the VM window was told, with the control lines written by then.
    final class VMWindowLog {
        var calls: [(shown: Bool, agent: [String], input: [String], openWindows: Int)] = []
    }

    @MainActor final class Rig {
        let root: URL
        let session: HvfEngineSession
        let factory = FakeFactory()
        let vmWindow = VMWindowLog()
        var clock: TimeInterval = 1000
        /// The app's real Mac windows (HvfAppWindowsFactory) instead of the fakes.
        let realWindows: Bool
        let visibleFrame: CGRect, backingScale: CGFloat
        var notices: [String] = [] // why the mode ended on its own
        /// The shown Mac window titled so (real windows): a closed one of an earlier test may still be in NSApp.windows,
        /// as under the CI's test runner, which drains no autorelease pool between tests.
        func macWindow(_ title: String) throws -> NSWindow {
            try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.title == title && $0.contentView is FBLayerView })
        }
        private(set) var controller: HvfAppWindowsController!

        init(realWindows: Bool = false, visibleFrame: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 875),
             backingScale: CGFloat = 2) throws {
            self.visibleFrame = visibleFrame; self.backingScale = backingScale
            self.realWindows = realWindows
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let config = HvfEngineConfig(
                targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: root.path,
                watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
                shareHostDir: nil, shareGuestDir: nil, virtioNet: true, virtioGpu3d: false,
                nvmeBufferedIO: true, ctlFilePath: root.appendingPathComponent("agent.ctl").path)
            try "BVAGENT READY host=test t=1\nBVAGENT SERVICE start t=2\n".write(
                to: root.appendingPathComponent("run.log"), atomically: true, encoding: .utf8)
            session = HvfEngineSession(config: config, repoRoot: root) { _ in true }
            session.ownedStartNow = { [unowned self] in self.clock }
            XCTAssertTrue(session.attachToRunningVM())
            // The VM window as laid out before: 1280x800 points.
            session.displayViewResized(to: CGSize(width: 1280, height: 800), scale: 2, settled: true)
            controller = makeController()
            controller.onNotice = { [unowned self] in notices.append($0) }
        }

        /// By default a 1440x900 screen with a 25 pt menu bar: the guest desktop asks for 1440x875 at 1x.
        func makeController() -> HvfAppWindowsController {
            let desktop = HvfAppWindowsDesktop(visibleFrame: visibleFrame, backingScale: backingScale, retina: nil)
            let log = vmWindow, factory = factory, root = root
            let windows: any HvfAppWindowFactory = realWindows ? HvfAppWindowsFactory(session: session) : factory
            return HvfAppWindowsController(session: session, factory: windows, desktop: desktop) { shown, hid in
                defer { hid() }
                log.calls.append((shown, Rig.lines(root, "agent.ctl"), Rig.lines(root, "input.ctl"),
                                  factory.made.filter { !$0.closed }.count))
            }
        }

        static func lines(_ root: URL, _ name: String) -> [String] {
            ((try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }
        var agent: [String] { Self.lines(root, "agent.ctl") }
        var input: [String] { Self.lines(root, "input.ctl") }
        var lists: [String] { agent.filter { $0.hasPrefix("WINLIST ") } }

        func log(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: root.appendingPathComponent("run.log"))
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            session.poll()
        }

        /// The guest answers the last WINLIST; each window is `hwnd x y w h title`, with `tokens` after some.
        func answer(_ windows: [(String, Int, Int, Int, Int, String)], foreground: String? = nil,
                    tokens: [String: String] = [:]) throws {
            try log(reply(windows, foreground: foreground, tokens: tokens))
        }

        /// The run.log lines of `answer`.
        func reply(_ windows: [(String, Int, Int, Int, Int, String)], foreground: String? = nil,
                   tokens: [String: String] = [:]) throws -> String {
            let command = try XCTUnwrap(lists.last)
            let records = windows.map { id, x, y, w, h, title in
                "BVAGENT \(command) WIN \(id) 7 \(x) \(y) \(w) \(h) \(Data(title.utf8).base64EncodedString())"
                    + (id == foreground ? " fg=1" : "") + (tokens[id].map { " " + $0 } ?? "") + "\n"
            }
            return records.joined() + "BVAGENT \(command) WINEND\n"
        }

        /// The session's ordered input route negotiated and ready (a synthetic owned boot, as HvfOrderedSessionTransportTests).
        func readyOrderedInput() throws {
            session.beginOwnedInputBoot()
            session.poll()
            let command = try XCTUnwrap(agent.last), id = command.split(separator: " ").last ?? ""
            try log("BVAGENT CMD \(command) exit=0\nBVINPUT_CAPS \(id) 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\n"
                    + "BVAGENT END \(command)\n")
            session.poll()
            XCTAssertEqual(session.inputDriver.router.state, .ready)
        }

        /// The agent's receipt for an ordered text request: Windows inserted all of `text`.
        func inserted(_ command: String, text: String) throws { try inserted(command, event: .text(text)) }

        /// The agent's receipt for an ordered request: Windows inserted all of `event`.
        func inserted(_ command: String, event: HvfOrderedInputQueue.Event) throws {
            let fields = command.split(separator: " "), label = fields.prefix(2).joined(separator: " ")
            let events = try XCTUnwrap(HvfGuestInputEncoding(event)).insertedEventCount
            try log("BVAGENT CMD \(label) exit=0\nBVINPUT_INSERTED \(fields[1]) \(events)\nBVAGENT END \(label)\n")
        }

        func clean() {
            session.timer?.invalidate()
            session.timer = nil // a session kept alive (a VM window) polls no more: its run.log watch checks it
            session.ownedStartNow = { 1000 } // nor reads this rig's clock
            try? FileManager.default.removeItem(at: root)
        }
    }
}
