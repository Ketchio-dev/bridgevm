import CoreGraphics
import Foundation
import XCTest
@testable import BridgeVMControl

/// App Windows against guest data that is odd but possible, with a real session on temporary run.log/agent.ctl/input.ctl
/// files and a fake window factory (as HvfAppWindowsControllerTests).
@MainActor
final class HvfAppWindowsGuestDataTests: XCTestCase {
    private final class FakeWindow: HvfAppMacWindow {
        var window: HvfAppWindow
        var frame: CGRect
        var crop: CGRect
        let owner: FakeWindow? // the window it is a child of
        var closed = false
        var behind: String? // the window it was last ordered behind
        var activations = 0
        init(window: HvfAppWindow, frame: CGRect, crop: CGRect, owner: FakeWindow?) {
            self.window = window; self.frame = frame; self.crop = crop; self.owner = owner
        }
        func update(_ window: HvfAppWindow, frame: CGRect, crop: CGRect) {
            self.window = window; self.frame = frame; self.crop = crop
        }
        func order(behind other: any HvfAppMacWindow) { behind = (other as? FakeWindow)?.window.id }
        func orderFront() {}
        func windowsAnswered() {}
        func activate() -> Bool { activations += 1; return true }
        func close() { closed = true }
    }

    private final class FakeFactory: HvfAppWindowFactory {
        var made: [FakeWindow] = []
        func makeWindow(for window: HvfAppWindow, frame: CGRect, crop: CGRect, owner: (any HvfAppMacWindow)?,
                        act: @escaping @MainActor (HvfAppWindowAction) -> Void) -> any HvfAppMacWindow {
            let fake = FakeWindow(window: window, frame: frame, crop: crop, owner: owner as? FakeWindow)
            made.append(fake)
            return fake
        }
        func window(_ id: String) -> FakeWindow? { made.last { $0.window.id == id } }
    }

    @MainActor private final class Rig {
        let root: URL
        let session: HvfEngineSession
        let factory = FakeFactory()
        var notices: [String] = []
        var clock: TimeInterval = 1000
        private(set) var controller: HvfAppWindowsController!

        /// By default a 1440x900 screen with a 25 pt menu bar: the guest desktop asks for 1440x875 at 1x.
        init(visibleFrame: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 875), backingScale: CGFloat = 2) throws {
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
            session.ownedStartNow = { [unowned self] in clock }
            XCTAssertTrue(session.attachToRunningVM())
            session.displayViewResized(to: CGSize(width: 1280, height: 800), scale: 2, settled: true)
            let desktop = HvfAppWindowsDesktop(visibleFrame: visibleFrame, backingScale: backingScale, retina: nil)
            controller = HvfAppWindowsController(session: session, factory: factory, desktop: desktop) { _, hid in hid() }
            controller.onNotice = { [unowned self] in notices.append($0) }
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
            let command = try XCTUnwrap(lists.last)
            let records = windows.map { id, x, y, w, h, title in
                "BVAGENT \(command) WIN \(id) 7 \(x) \(y) \(w) \(h) \(Data(title.utf8).base64EncodedString())"
                    + (id == foreground ? " fg=1" : "") + (tokens[id].map { " " + $0 } ?? "") + "\n"
            }
            try log(records.joined() + "BVAGENT \(command) WINEND\n")
        }

        func clean() {
            session.timer?.invalidate()
            session.ownedStartNow = { 1000 }
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// A drop-down inside Notepad needs no Mac window: Notepad's crop shows it. Windows moves Notepad and leaves the
    /// drop-down where it is: the drop-down gets a Mac window of its own at once, and loses it when Notepad covers it
    /// again.
    func testAPopupInsideItsOwnerGetsAMacWindowWhenTheOwnerMovesAway() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("46", 10, 30, 100, 100, "ComboLBox"), ("42", 0, 0, 640, 480, "Notepad")],
                       tokens: ["46": "own=42 pop=1"])
        XCTAssertNil(rig.factory.window("46"), "inside its owner: in the owner's crop")

        try rig.log("BVAGENT WINCHANGED at=1 move=42,800,300,640,480\n")
        let notepad = try XCTUnwrap(rig.factory.window("42"))
        let dropDown = try XCTUnwrap(rig.factory.window("46"), "uncovered by its owner's move: a Mac window of its own")
        XCTAssertTrue(dropDown.owner === notepad)
        XCTAssertEqual(dropDown.crop, CGRect(x: 10, y: 30, width: 100, height: 100), "where Windows left it")
        XCTAssertEqual(rig.lists.count, 1, "no list for a move")

        try rig.log("BVAGENT WINCHANGED at=2 move=42,0,0,640,480\n")
        XCTAssertTrue(dropDown.closed, "inside its owner again")
        rig.controller.leave()
    }

    /// A move= or a row whose frame no Windows window has (Windows' coordinates stay within ±32768) makes no Mac
    /// window: the move lists the windows again, and the row fails the list as any malformed row does. The Mac windows stay
    /// while the list is asked again; the third failure in a row ends the mode.
    func testAbsurdGuestFramesMakeNoMacWindow() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("43", 0, 0, 640, 480, "Notepad")])
        let notepad = try XCTUnwrap(rig.factory.window("43"))

        try rig.log("BVAGENT WINCHANGED at=1 move=43,-2147483648,0,2147483647,2147483647\n")
        XCTAssertEqual(notepad.frame, CGRect(x: 0, y: 395, width: 640, height: 480), "not moved")
        XCTAssertEqual(rig.lists.count, 2, "listed again")

        for failure in 1...3 {
            XCTAssertTrue(rig.controller.isActive && !notepad.closed, "before failure \(failure)")
            try rig.answer([("42", 0, 0, 2147483647, 2147483647, "Huge"), ("43", 0, 0, 640, 480, "Notepad")])
            XCTAssertNil(rig.factory.window("42"))
            rig.clock += 1; rig.session.poll()
        }
        XCTAssertFalse(rig.controller.isActive)
        XCTAssertEqual(rig.notices, [HvfAppWindows.listFailedNotice])
    }

    /// Windows, busy, could not list its windows once: the Mac windows stay and the next list is followed.
    func testOneFailedListKeepsTheMode() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("43", 0, 0, 640, 480, "Notepad")])
        let notepad = try XCTUnwrap(rig.factory.window("43"))
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.log("BVAGENT \(try XCTUnwrap(rig.lists.last)) -> ERR WINLIST unavailable\n")
        XCTAssertTrue(rig.controller.isActive)
        XCTAssertFalse(notepad.closed)
        XCTAssertEqual(rig.notices, [])
        XCTAssertEqual(rig.lists.count, 2, "not asked again at once")
        rig.clock += 1; rig.session.poll()
        XCTAssertEqual(rig.lists.count, 3)
        try rig.answer([("43", 0, 0, 640, 480, "Notes")])
        XCTAssertEqual(notepad.window.title, "Notes")
        rig.controller.leave()
    }

    /// Notepad is listed again as a popup (an inconsistent row): its Mac window is made again, and so is Save As, owned
    /// by it, as a child of the new one rather than of the closed one; the new Notepad is stacked behind Word as in
    /// Windows, and Save As, Windows' foreground window, is key again.
    func testWindowsOwnedByAWindowMadeAgainFollowIt() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        let rows = [("43", 100, 80, 500, 400, "Save As"), ("44", 300, 300, 640, 480, "Word"),
                    ("42", 0, 0, 640, 480, "Notepad")]
        try rig.answer(rows, foreground: "43", tokens: ["43": "own=42"])
        let oldNotepad = try XCTUnwrap(rig.factory.window("42")), oldSaveAs = try XCTUnwrap(rig.factory.window("43"))
        XCTAssertEqual(oldSaveAs.activations, 1)

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer(rows, foreground: "43", tokens: ["43": "own=42", "42": "pop=1"])
        let notepad = try XCTUnwrap(rig.factory.window("42")), saveAs = try XCTUnwrap(rig.factory.window("43"))
        XCTAssertTrue(oldNotepad.closed && notepad !== oldNotepad, "a popup from the start")
        XCTAssertTrue(oldSaveAs.closed, "not left on the closed Mac window")
        XCTAssertTrue(saveAs.owner === notepad, "a child of the new one")
        XCTAssertEqual(notepad.behind, "44", "behind Word, as in Windows")
        XCTAssertEqual(saveAs.activations, 1, "Windows' foreground window is key again")
        rig.controller.leave()
    }

    /// A screen whose visible frame is past the guest's largest mode (3840x2160) in one direction only, at 1x: an
    /// ultrawide, a 4K screen in portrait. The guest desktop keeps the screen's aspect within that mode, so the Mac
    /// windows scale x and y alike, as their views fit the crop (HvfDisplayFit): a click just inside any edge of an app
    /// window's Mac window lands inside its crop, not in a see-through bar outside it.
    func testAScreenPastTheLargestModeKeepsClicksInsideTheCrop() throws {
        for (screen, request) in [(CGSize(width: 5120, height: 1415), "RESIZE 3840x1061"),
                                  (CGSize(width: 2160, height: 3815), "RESIZE 1223x2160")] {
            let rig = try Rig(visibleFrame: CGRect(origin: .zero, size: screen), backingScale: 1)
            defer { rig.clean() }
            XCTAssertTrue(rig.controller.enter())
            let sent = try XCTUnwrap(rig.input.last)
            XCTAssertEqual(sent, request, "the largest size of the screen's aspect")
            let size = sent.dropFirst("RESIZE ".count).split(separator: "x").compactMap { Double($0) }
            let image = CGSize(width: size[0], height: size[1]) // the guest desktop, as the guest takes it

            try rig.answer([("42", 207, 200, 800, 600, "Notepad")], tokens: ["42": "outer=200,200,814,607"])
            let notepad = try XCTUnwrap(rig.factory.window("42"))
            let view = notepad.frame.size
            for point in [CGPoint(x: 1, y: view.height / 2), CGPoint(x: view.width - 1, y: view.height / 2),
                          CGPoint(x: view.width / 2, y: 1), CGPoint(x: view.width / 2, y: view.height - 1)] {
                let pointer = try XCTUnwrap(HvfDisplayCoordinates.absolutePointer(
                    location: point, viewSize: view, imageSize: image, crop: notepad.crop))
                let guest = CGPoint(x: CGFloat(pointer.x) / 32_767 * image.width,
                                    y: CGFloat(pointer.y) / 32_767 * image.height)
                XCTAssertTrue(notepad.crop.contains(guest),
                              "\(screen): \(point) in a \(view) Mac window reaches guest \(guest), outside \(notepad.crop)")
            }
            rig.controller.leave()
        }
    }
}
