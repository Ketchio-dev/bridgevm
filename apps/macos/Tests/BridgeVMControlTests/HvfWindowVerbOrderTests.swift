#if canImport(AppKit)
import AppKit
import XCTest
@testable import BridgeVMControl

/// App Windows' window verbs (HvfAppWindowsController.act) wait for input routed before them on input.ctl too: the
/// VMM's queue, and a fallback's hand-back of ordered input (HvfSessionInputDriver.sendAfterInput). The ordered
/// route's receipts: HvfAppWindowsControllerTests.testFocusWaitsForInputTypedBeforeIt.
@MainActor
final class HvfWindowVerbOrderTests: XCTestCase {
    private final class FakeWindow: HvfAppMacWindow {
        var window: HvfAppWindow
        let act: @MainActor (HvfAppWindowAction) -> Void
        init(window: HvfAppWindow, act: @escaping @MainActor (HvfAppWindowAction) -> Void) {
            self.window = window; self.act = act
        }
        func update(_ window: HvfAppWindow, frame: CGRect, crop: CGRect) { self.window = window }
        func order(behind other: any HvfAppMacWindow) {}
        func activate() {}
        func close() {}
    }

    private final class FakeFactory: HvfAppWindowFactory {
        var made: [FakeWindow] = []
        func makeWindow(for window: HvfAppWindow, frame: CGRect, crop: CGRect, owner: (any HvfAppMacWindow)?,
                        act: @escaping @MainActor (HvfAppWindowAction) -> Void) -> any HvfAppMacWindow {
            let fake = FakeWindow(window: window, act: act)
            made.append(fake)
            return fake
        }
        func window(_ id: String) -> FakeWindow? { made.last { $0.window.id == id } }
    }

    @MainActor private final class Rig {
        let root: URL
        let session: HvfEngineSession
        let factory = FakeFactory()
        var clock: TimeInterval = 1000 // the input driver's (guest) clock
        private(set) var controller: HvfAppWindowsController!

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
            session.timer?.invalidate() // polls come from the test
            session.inputDriver.now = { [unowned self] in Date(timeIntervalSinceReferenceDate: clock) }
            session.displayViewResized(to: CGSize(width: 1280, height: 800), scale: 2, settled: true)
            let desktop = HvfAppWindowsDesktop(visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875), backingScale: 2,
                                               retina: nil)
            controller = HvfAppWindowsController(session: session, factory: factory, desktop: desktop) { _ in }
        }

        static func lines(_ root: URL, _ name: String) -> [String] {
            ((try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }
        var agent: [String] { Self.lines(root, "agent.ctl") }
        var input: [String] { Self.lines(root, "input.ctl") }
        var focuses: [String] { agent.filter { $0.hasPrefix("WINFOCUS ") } }

        func log(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: root.appendingPathComponent("run.log"))
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            session.poll()
        }

        /// Notepad (42, foreground), Calculator (43) and Word (44).
        func showWindows() throws {
            XCTAssertTrue(controller.enter())
            let command = try XCTUnwrap(agent.last { $0.hasPrefix("WINLIST ") })
            let records = [("42", "Notepad", 0), ("43", "Calculator", 700), ("44", "Word", 300)].map { id, title, x in
                "BVAGENT \(command) WIN \(id) 7 \(x) 0 300 400 \(Data(title.utf8).base64EncodedString())"
                    + (id == "42" ? " fg=1" : "") + "\n"
            }
            try log(records.joined() + "BVAGENT \(command) WINEND\n")
        }

        func becameKey(_ id: String) throws { try XCTUnwrap(factory.window(id)).act(.becameKey) }

        /// The VMM took `count` KEY lines off its queue (HvfLegacyInputActivity.takesCommand).
        func vmmTook(_ count: Int = 1) throws {
            try log(String(repeating: "live input accepted: command=Key(<redacted>)\n", count: count))
        }

        func later(_ seconds: TimeInterval) { clock += seconds; session.poll() }

        func readyOrderedInput() throws {
            session.beginOwnedInputBoot()
            session.poll()
            let command = try XCTUnwrap(agent.last), id = command.split(separator: " ").last ?? ""
            try log("BVAGENT CMD \(command) exit=0\nBVINPUT_CAPS \(id) 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\n"
                    + "BVAGENT END \(command)\n")
            session.poll() // the switch
            XCTAssertEqual(session.inputDriver.router.state, .ready)
        }

        /// SendInput inserted nothing (a lock, sign-in or UAC screen): a fallback hands the queue back to input.ctl.
        func notInserted(_ command: String) throws {
            let words = command.split(separator: " "), label = words.prefix(2).joined(separator: " ")
            try log("BVAGENT CMD \(label) exit=1\nBVINPUT_FAILED \(words[1]) Exception calling \"Insert\" with \"1\" "
                    + "argument(s): \"unicode-input-incomplete inserted=0 requested=2\"\nBVAGENT END \(label)\n")
        }

        /// The agent rejected the request: a request failure, basic keyboard and mouse until an agent restart.
        func rejected(_ command: String) throws {
            let words = command.split(separator: " "), label = words.prefix(2).joined(separator: " ")
            try log("BVAGENT CMD \(label) exit=1\nBVINPUT_FAILED \(words[1]) some agent error\nBVAGENT END \(label)\n")
        }

        func clean() {
            controller.leave()
            session.timer?.invalidate()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func hex(_ text: String) -> String { "KEY text-hex:" + text.utf8.map { String(format: "%02x", $0) }.joined() }

    /// An attached session types on input.ctl: "hello" typed into Notepad waits in the VMM's queue when the user picks
    /// Word and then Calculator. Only Calculator's focus goes, once the VMM took the text and its reports had a second;
    /// a later focus with nothing typed since goes at once.
    func testOnInputCtlFocusWaitsForTheVMMToTakeTextTypedBeforeIt() throws {
        let rig = try Rig(); defer { rig.clean() }
        try rig.showWindows()
        rig.session.sendText("hello")
        XCTAssertEqual(rig.input.last, Self.hex("hello"))
        try rig.becameKey("44")
        try rig.becameKey("43")
        rig.later(0.5)
        XCTAssertEqual(rig.focuses, [], "the VMM has not taken Notepad's text")

        try rig.vmmTook()
        XCTAssertEqual(rig.focuses, [], "its reports still reach Windows")
        rig.later(1)
        XCTAssertEqual(rig.focuses, ["WINFOCUS 43"], "the newest focus, once")

        try rig.becameKey("42")
        XCTAssertEqual(rig.focuses, ["WINFOCUS 43", "WINFOCUS 42"], "nothing typed since: at once")

        rig.session.sendText("lost") // the VMM drops it with no line of its own (a full queue)
        try rig.becameKey("43")
        rig.later(4.5)
        XCTAssertEqual(rig.focuses.count, 2)
        rig.later(0.5)
        XCTAssertEqual(rig.focuses.last, "WINFOCUS 43", "a VMM idle for 5 s owes nothing more")
    }

    /// Basic keyboard and mouse after a request failure: the same, and a focus typed between two others is kept.
    func testInFallbackFocusWaitsForTheVMMToTakeTextTypedBeforeIt() throws {
        let rig = try Rig(); defer { rig.clean() }
        try rig.readyOrderedInput()
        try rig.showWindows()
        rig.session.sendText("x")
        try rig.rejected(try XCTUnwrap(rig.agent.last))
        XCTAssertEqual(rig.session.inputDriver.router.failure, .requestFailed)
        rig.session.sendText("hello")
        XCTAssertEqual(rig.input.last, Self.hex("hello"))
        try rig.becameKey("44")
        rig.session.sendText("12") // typed into Word
        try rig.becameKey("43")
        XCTAssertEqual(rig.focuses, [])

        try rig.vmmTook()
        rig.later(1)
        XCTAssertEqual(rig.focuses, ["WINFOCUS 44"], "Word's focus once the VMM took hello, not Calculator's yet")
        try rig.vmmTook()
        rig.later(1)
        XCTAssertEqual(rig.focuses, ["WINFOCUS 44", "WINFOCUS 43"], "Calculator's once it took Word's 12")
    }

    /// "abc" typed into Notepad goes to the agent, the user picks Calculator and types "12": Windows inserts none of
    /// abc (a lock or UAC screen), so both go to input.ctl. abc first, then Calculator's focus once the VMM took abc,
    /// then 12 and what was typed in the meantime.
    func testAFallbackWritesInputRoutedAfterAHeldFocusAfterTheFocus() throws {
        let rig = try Rig(); defer { rig.clean() }
        try rig.readyOrderedInput()
        try rig.showWindows()
        rig.session.sendText("abc")
        let abc = try XCTUnwrap(rig.agent.last)
        try rig.becameKey("43")
        rig.session.sendText("12")
        let input = rig.input.count
        var focusedFirst: [Bool] = []
        let replay = rig.session.inputDriver.onLegacyReplay
        rig.session.inputDriver.onLegacyReplay = { events in
            focusedFirst.append(rig.focuses == ["WINFOCUS 43"])
            replay?(events)
        }

        try rig.notInserted(abc)
        XCTAssertEqual(Array(rig.input.dropFirst(input)), [Self.hex("abc")], "only what was typed before the focus")
        XCTAssertEqual(rig.focuses, [])
        rig.session.sendText("z") // typed into Calculator meanwhile
        try rig.vmmTook()
        XCTAssertEqual(rig.focuses, [])
        rig.later(1)
        XCTAssertEqual(rig.focuses, ["WINFOCUS 43"])
        XCTAssertEqual(Array(rig.input.dropFirst(input)), [Self.hex("abc"), Self.hex("12"), Self.hex("z")])
        XCTAssertEqual(focusedFirst, [false, true], "Calculator's text after its focus")
    }
}
#endif
