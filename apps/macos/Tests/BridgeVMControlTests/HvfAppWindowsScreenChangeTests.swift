import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import BridgeVMControl

/// App Windows when the Mac screen changes while it is on, with a real session on temporary run.log/agent.ctl/input.ctl
/// files and a fake window factory (as HvfAppWindowsControllerTests).
@MainActor
final class HvfAppWindowsScreenChangeTests: XCTestCase {
    private final class FakeWindow: HvfAppMacWindow {
        var window: HvfAppWindow
        var frame: CGRect
        var updates = 0
        init(window: HvfAppWindow, frame: CGRect) { self.window = window; self.frame = frame }
        func update(_ window: HvfAppWindow, frame: CGRect, crop: CGRect) {
            self.window = window; self.frame = frame; updates += 1
        }
        func order(behind other: any HvfAppMacWindow) {}
        func orderFront() {}
        func windowsAnswered() {}
        func activate() -> Bool { false }
        func close() {}
    }

    private final class FakeFactory: HvfAppWindowFactory {
        var made: [FakeWindow] = []
        func makeWindow(for window: HvfAppWindow, frame: CGRect, crop: CGRect, owner: (any HvfAppMacWindow)?,
                        act: @escaping @MainActor (HvfAppWindowAction) -> Void) -> any HvfAppMacWindow {
            let fake = FakeWindow(window: window, frame: frame)
            made.append(fake)
            return fake
        }
        func window(_ id: String) -> FakeWindow? { made.last { $0.window.id == id } }
    }

    @MainActor private final class Rig {
        let root: URL
        let session: HvfEngineSession
        let factory = FakeFactory()
        let controller: HvfAppWindowsController

        init() throws {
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
            session.ownedStartNow = { 1000 }
            XCTAssertTrue(session.attachToRunningVM())
            // The VM window as laid out before: 1280x800 points.
            session.displayViewResized(to: CGSize(width: 1280, height: 800), scale: 2, settled: true)
            // A 1440x900 screen with a 25 pt menu bar and the Dock hidden: the guest desktop asks for 1440x875.
            let desktop = HvfAppWindowsDesktop(visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
                                               backingScale: 2, retina: nil)
            controller = HvfAppWindowsController(session: session, factory: factory, desktop: desktop) { _ in }
        }

        static func lines(_ root: URL, _ name: String) -> [String] {
            ((try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }
        var agent: [String] { Self.lines(root, "agent.ctl") }
        var input: [String] { Self.lines(root, "input.ctl") }
        var lists: [String] { agent.filter { $0.hasPrefix("WINLIST ") } }

        /// The guest answers the last WINLIST; each window is `hwnd x y w h title`, with `tokens` after some.
        func answer(_ windows: [(String, Int, Int, Int, Int, String)], tokens: [String: String] = [:]) throws {
            let command = try XCTUnwrap(lists.last)
            let records = windows.map { id, x, y, w, h, title in
                "BVAGENT \(command) WIN \(id) 7 \(x) \(y) \(w) \(h) \(Data(title.utf8).base64EncodedString())"
                    + (tokens[id].map { " " + $0 } ?? "") + "\n"
            }
            let handle = try FileHandle(forWritingTo: root.appendingPathComponent("run.log"))
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((records.joined() + "BVAGENT \(command) WINEND\n").utf8))
            session.poll()
        }

        func clean() {
            session.timer?.invalidate()
            session.timer = nil
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// The Dock moves to the left while App Windows is on: the guest desktop takes the screen's new size, every Mac
    /// window (an owned one too) its new place, and the windows are listed again. Leave still restores the VM window's
    /// size from before Enter.
    func testANewScreenDesktopResizesTheGuestAndMovesTheMacWindows() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("43", 700, 100, 300, 150, "Find"), ("42", 10, 20, 300, 200, "Notepad")],
                       tokens: ["43": "own=42"])
        let notepad = try XCTUnwrap(rig.factory.window("42")), find = try XCTUnwrap(rig.factory.window("43"))
        XCTAssertEqual(notepad.frame, CGRect(x: 10, y: 655, width: 300, height: 200))
        XCTAssertEqual(rig.input, ["RESIZE 1280x800", "RESIZE 1440x875"])
        XCTAssertEqual(rig.lists.count, 1)

        // The Dock, 80 points wide, now on the left.
        let docked = HvfAppWindowsDesktop(visibleFrame: CGRect(x: 80, y: 0, width: 1360, height: 875), backingScale: 2,
                                          retina: nil)
        rig.controller.useDesktop(docked)
        XCTAssertEqual(rig.input, ["RESIZE 1280x800", "RESIZE 1440x875", "RESIZE 1360x875"],
                       "the guest takes the new size")
        XCTAssertEqual(notepad.frame, CGRect(x: 90, y: 655, width: 300, height: 200), "beside the Dock")
        XCTAssertEqual(find.frame, CGRect(x: 780, y: 625, width: 300, height: 150), "an owned window too")
        XCTAssertEqual(rig.factory.made.count, 2, "moved, not made again")
        XCTAssertEqual(rig.lists.count, 2, "Windows moves its windows to fit its new desktop: listed again")

        rig.controller.useDesktop(docked)
        XCTAssertEqual(rig.input.count, 3, "the same desktop again changes nothing")
        XCTAssertEqual(notepad.updates, 1)
        XCTAssertEqual(rig.lists.count, 2)

        rig.controller.leave()
        XCTAssertEqual(rig.input.last, "RESIZE 1280x800", "Leave restores the size from before Enter")
    }
}
