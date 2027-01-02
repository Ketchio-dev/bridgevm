import AppKit
import Combine
import CoreGraphics
import Foundation
import XCTest
@testable import BridgeVMControl

/// App Windows against a real session on temporary run.log/agent.ctl/input.ctl files and a fake window factory.
@MainActor
final class HvfAppWindowsControllerTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        MainActor.assumeIsolated { HvfDisplayWindowPlacement.experimentalName = "BridgeVM display test \(getpid())" }
    }

    private typealias FakeWindow = HvfAppWindowsRig.FakeWindow
    private typealias FakeFactory = HvfAppWindowsRig.FakeFactory
    private typealias Rig = HvfAppWindowsRig.Rig

    /// While App Windows is on, a window list is read as soon as run.log grows, not at the session's next poll.
    func testWindowListsAreReadAsRunLogGrows() throws {
        let rig = try Rig(); defer { rig.clean() }
        // A timer that never fires stands for the 100 ms poll: only the run.log watch reads the answer.
        rig.session.timer?.invalidate()
        rig.session.timer = Timer(timeInterval: 3600, repeats: false) { _ in }
        XCTAssertTrue(rig.controller.enter())
        let command = try XCTUnwrap(rig.lists.last)
        let handle = try FileHandle(forWritingTo: rig.root.appendingPathComponent("run.log"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(("BVAGENT \(command) WIN 42 7 10 20 300 200 \(Data("Notepad".utf8).base64EncodedString())\n"
            + "BVAGENT \(command) WINEND\n").utf8))
        try handle.close()
        let deadline = Date().addingTimeInterval(2)
        while rig.factory.made.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertEqual(rig.factory.made.map(\.window.id), ["42"])
    }

    func testEnterAndLeaveSendVerbsInOrderAndRestoreTheDisplaySize() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertEqual(rig.input, ["RESIZE 1280x800"])
        XCTAssertTrue(rig.controller.enter())
        XCTAssertTrue(rig.session.appWindows === rig.controller)
        XCTAssertEqual(rig.vmWindow.calls.count, 1)
        let hidden = try XCTUnwrap(rig.vmWindow.calls.first)
        XCTAssertFalse(hidden.shown)
        XCTAssertEqual(hidden.agent, ["SHELLBAR hide", "WINWATCH on"], "the list goes after the VM window hides")
        XCTAssertEqual(hidden.input, ["RESIZE 1280x800", "RESIZE 1440x875"], "the screen's size before")
        XCTAssertEqual(rig.agent.count, 3)
        XCTAssertEqual(rig.lists.count, 1)

        try rig.answer([("42", 10, 20, 300, 200, "Notepad")])
        let notepad = try XCTUnwrap(rig.factory.window("42"))
        XCTAssertEqual(notepad.window.title, "Notepad")
        XCTAssertEqual(notepad.frame, CGRect(x: 10, y: 655, width: 300, height: 200))

        rig.controller.leave()
        XCTAssertFalse(rig.controller.isActive)
        XCTAssertNil(rig.session.appWindows)
        XCTAssertTrue(notepad.closed)
        let shown = try XCTUnwrap(rig.vmWindow.calls.last)
        XCTAssertTrue(shown.shown)
        XCTAssertEqual(Array(shown.agent.suffix(2)), ["SHELLBAR show", "WINWATCH off"])
        XCTAssertEqual(shown.input, ["RESIZE 1280x800", "RESIZE 1440x875", "RESIZE 1280x800"], "restored before it shows")
        XCTAssertEqual(shown.openWindows, 0)
        rig.controller.leave()
        XCTAssertEqual(rig.vmWindow.calls.count, 2, "a second leave does nothing")
    }

    /// WINLIST waits for the one under way; a 500 ms fallback asks again until the agent says WINCHANGED.
    func testOneListAtATimeWithFallbackUntilChangesArePushed() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([])
        XCTAssertEqual(rig.lists.count, 1)
        rig.clock += 0.4; rig.session.poll()
        XCTAssertEqual(rig.lists.count, 1, "not before the fallback interval")
        rig.clock += 0.2; rig.session.poll()
        XCTAssertEqual(rig.lists.count, 2, "fallback")

        try rig.log("BVAGENT WINCHANGED\nBVAGENT WINCHANGED\n")
        rig.clock += 5; rig.session.poll()
        XCTAssertEqual(rig.lists.count, 2, "never two lists at a time")
        try rig.answer([("42", 0, 0, 640, 480, "Mail")])
        XCTAssertEqual(rig.lists.count, 3, "the change that came meanwhile is listed at once")
        try rig.answer([("42", 0, 0, 640, 480, "Mail")])
        rig.clock += 5; rig.session.poll()
        XCTAssertEqual(rig.lists.count, 3, "with WINCHANGED seen, no fallback")
        try rig.log("BVAGENT WINCHANGED\n")
        XCTAssertEqual(rig.lists.count, 4)
        XCTAssertEqual(rig.factory.made.count, 1, "an unchanged window is not made again")
        rig.controller.leave()
    }

    /// Found live: after Windows restarted, or once its last app closed, App Windows showed nothing of the VM and said
    /// nothing. With an empty list the notice panel says how to go on, until Windows shows a window; closed, it stays
    /// closed until then.
    func testAnEmptyListSaysHowToGoOn() throws {
        _ = NSApplication.shared
        let wasActive = HvfAppWindowsNoticePanel.appIsActive
        HvfAppWindowsNoticePanel.appIsActive = { true }
        defer { HvfAppWindowsNoticePanel.appIsActive = wasActive }
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.log("BVAGENT WINWATCH on -> OK WINWATCH\n")
        func settle(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(2)
            while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        settle { rig.controller.notices != nil }
        let notices = try XCTUnwrap(rig.controller.notices), panel = notices.panel
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(panel.isVisible, "no list yet: nothing to say")

        try rig.answer([])
        settle { panel.isVisible }
        XCTAssertTrue(panel.isVisible, "no window: the panel says how to go on")
        XCTAssertTrue(notices.empty.shown)

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("42", 0, 0, 640, 480, "Notepad")], foreground: "42")
        settle { !panel.isVisible }
        XCTAssertFalse(panel.isVisible, "a window shows: the notice goes")

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([])
        settle { panel.isVisible }
        XCTAssertTrue(panel.isVisible, "the last window closed: the notice is back")
        notices.empty.dismissed = true // its close button
        settle { !panel.isVisible }
        XCTAssertFalse(panel.isVisible, "closed")
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([])
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(panel.isVisible, "stays closed while nothing shows")
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("42", 0, 0, 640, 480, "Notepad")], foreground: "42")
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([])
        settle { panel.isVisible }
        XCTAssertTrue(panel.isVisible, "a window came and went: it says so again")
    }

    /// Found by review: the notice panel stood over Start's bottom row (its account and power buttons) while Start was
    /// open, and while the VM was paused the empty strip still said a Dock click opens Start, which a paused VM never
    /// gets. Now the panel waits while a shell flyout or a notification is listed, and a paused VM's strip offers Resume.
    func testTheNoticePanelStandsAsideForStartAndOffersResumeWhilePaused() throws {
        _ = NSApplication.shared
        let wasActive = HvfAppWindowsNoticePanel.appIsActive
        HvfAppWindowsNoticePanel.appIsActive = { true }
        defer { HvfAppWindowsNoticePanel.appIsActive = wasActive }
        let rig = try Rig(); defer { rig.clean() }
        rig.session.timer?.invalidate()
        rig.session.timer = nil // no poll reads this Mac's free space over the notice set below
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.log("BVAGENT WINWATCH on -> OK WINWATCH\n")
        func settle(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(2)
            while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        settle { rig.controller.notices != nil }
        let panel = try XCTUnwrap(rig.controller.notices?.panel)
        try rig.answer([("42", 0, 0, 640, 480, "Notepad")], foreground: "42")
        rig.session.lowSpaceNotice.update(free: 1_000_000_000, drive: nil, running: true)
        settle { panel.isVisible }
        XCTAssertTrue(panel.isVisible, "the low-space notice shows")

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("90", 400, 175, 640, 700, "Start"), ("42", 0, 0, 640, 480, "Notepad")],
                       tokens: ["90": "pop=1"])
        settle { !panel.isVisible }
        XCTAssertFalse(panel.isVisible, "Start is open where the panel stands: the panel waits")
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("42", 0, 0, 640, 480, "Notepad")], foreground: "42")
        settle { panel.isVisible }
        XCTAssertTrue(panel.isVisible, "Start closed: the notice is back")

        rig.session.lowSpaceNotice.reset()
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([])
        rig.session.pause = .paused
        func enhanced(_ on: Bool) { // SwiftUI builds its accessibility tree, which finds the button, for a client only
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                             with: on as NSNumber, with: "AXEnhancedUserInterface")
        }
        enhanced(true)
        defer { enhanced(false) }
        var resume = false
        settle { resume = Self.hasElement(in: panel.contentView, id: "bridgevm.appWindows.empty.resume"); return resume }
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(resume, "paused with no window: the strip offers Resume")
        rig.session.pause = .running
    }

    /// App Windows hid the Windows taskbar, so a tray icon (OneDrive, a VPN client) and its menu could not be reached.
    /// Asked for (Virtual Machine › Show Windows Taskbar), Windows shows it (SHELLBAR show, a new Guest Tools too), its
    /// row (bar=1) gets a Mac window at the bottom of the screen that is never key and covers nothing, and the notice
    /// panel stands above it. Asked to hide it, it hides again.
    func testTheWindowsTaskbarShowsAtTheBottomWhenAsked() throws {
        _ = NSApplication.shared
        let wasActive = HvfAppWindowsNoticePanel.appIsActive
        HvfAppWindowsNoticePanel.appIsActive = { true }
        defer { HvfAppWindowsNoticePanel.appIsActive = wasActive }
        let rig = try Rig(); defer { rig.clean() }
        rig.controller.showTaskbar(true)
        XCTAssertEqual(rig.agent, [], "nothing to tell before the mode runs")
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        XCTAssertEqual(Array(rig.agent.prefix(2)), ["SHELLBAR show", "WINWATCH on"])
        try rig.log("BVAGENT WINWATCH on -> OK WINWATCH\n")
        func settle(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(2)
            while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        settle { rig.controller.notices != nil }
        let panel = try XCTUnwrap(rig.controller.notices?.panel)
        let taskbar = ("65730", 0, 827, 1440, 48, "Taskbar"), notepad = ("42", 0, 0, 640, 480, "Notepad")
        try rig.answer([taskbar], tokens: ["65730": "pop=1 bar=1"])
        let bar = try XCTUnwrap(rig.factory.window("65730"))
        XCTAssertTrue(bar.window.taskbar && bar.window.popup)
        XCTAssertNil(bar.owner)
        XCTAssertEqual(bar.frame, CGRect(x: 0, y: 0, width: 1440, height: 48), "at the bottom of the screen")
        settle { panel.isVisible }
        XCTAssertTrue(panel.isVisible, "no app is open, and the taskbar is no flyout the panel waits for")
        XCTAssertEqual(panel.frame.minY, 48, "the panel stands above the taskbar")

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([taskbar, notepad], foreground: "42", tokens: ["65730": "pop=1 bar=1"])
        XCTAssertEqual([bar.activations, try XCTUnwrap(rig.factory.window("42")).activations], [0, 1])
        settle { !panel.isVisible }
        XCTAssertFalse(panel.isVisible, "an app is open")

        let restarted = rig.agent.count
        try rig.log("BVAGENT re-READY host=test t=6\n")
        XCTAssertEqual(rig.agent.dropFirst(restarted).first, "SHELLBAR show", "a new Guest Tools shows it too")
        try rig.answer([taskbar, notepad], foreground: "42", tokens: ["65730": "pop=1 bar=1"])

        let hidden = rig.agent.count
        rig.controller.showTaskbar(false)
        XCTAssertEqual(rig.agent.dropFirst(hidden).first, "SHELLBAR hide")
        XCTAssertTrue(rig.agent.last?.hasPrefix("WINLIST ") == true, "listed again: the taskbar is gone")
        try rig.answer([notepad], foreground: "42")
        XCTAssertTrue(bar.closed)
        rig.controller.leave()
        XCTAssertEqual(Array(rig.agent.suffix(2)), ["SHELLBAR show", "WINWATCH off"], "the VM window shows it as before")
    }

    /// The choice is the VM's, as App Windows itself (HvfDisplayWindowPlacement): kept for its next App Windows, made
    /// from the menu while the mode runs or waits.
    func testTheTaskbarChoiceIsKeptForTheVM() throws {
        try XCTSkipIf(NSScreen.main == nil, "no screen to size the guest desktop")
        let saved = HvfAppWindowsController.makeFactory
        defer { HvfAppWindowsController.makeFactory = saved }
        let rig = try Rig(); defer { rig.clean() }
        let placement = HvfDisplayWindowPlacement(config: rig.session.config)
        defer {
            UserDefaults.standard.removeObject(forKey: placement.appWindowsKey)
            UserDefaults.standard.removeObject(forKey: placement.taskbarKey)
        }
        placement.taskbar = false
        let factory = rig.factory
        HvfAppWindowsController.makeFactory = { _ in factory }
        let display = HvfDisplayWindowState(session: rig.session)
        display.toggleAppWindows()
        let active = try XCTUnwrap(rig.session.appWindows)
        XCTAssertFalse(HvfVirtualMachineMenuState(session: rig.session).taskbarShown)
        let sent = rig.agent.count
        display.perform(.taskbar)
        XCTAssertTrue(placement.taskbar && active.showsTaskbar)
        XCTAssertTrue(HvfVirtualMachineMenuState(session: rig.session).taskbarShown)
        XCTAssertEqual(rig.agent.dropFirst(sent).first, "SHELLBAR show")
        display.toggleAppWindows() // left

        let next = try Rig(); defer { next.clean() }
        let nextFactory = next.factory
        HvfAppWindowsController.makeFactory = { _ in nextFactory }
        HvfDisplayWindowState(session: next.session).toggleAppWindows()
        XCTAssertTrue(try XCTUnwrap(next.session.appWindows).showsTaskbar, "kept for the VM's next App Windows")
        XCTAssertEqual(next.agent.first, "SHELLBAR show")
        HvfDisplayWindowState(session: next.session).perform(.taskbar)
        XCTAssertFalse(placement.taskbar)
        HvfDisplayWindowState(session: next.session).toggleAppWindows()
    }

    /// Whether the SwiftUI accessibility tree under `root` has a node with identifier `id`.
    private static func hasElement(in root: Any?, id: String) -> Bool {
        func get(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        var pending = [root as? NSObject].compactMap { $0 }
        var seen = Set<ObjectIdentifier>()
        while let object = pending.popLast(), seen.count < 5_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if get(object, "accessibilityIdentifier") as? String == id { return true }
            pending.append(contentsOf: (get(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject })
        }
        return false
    }

    /// Found by review (real windows, BridgeVM active): making Windows' new foreground window key brought it to the
    /// front of the Mac's windows after they were stacked, over a notification Windows shows above it, and over an
    /// always-on-top window (Task Manager) after Alt+Tab; an unchanged list never put them back.
    func testTheForegroundWindowMadeKeyStaysBelowWhatWindowsKeepsAboveIt() throws {
        let restore = try makeBridgeVMActive(); defer { restore() }
        let titles: Set = ["Toast", "TaskMgr", "Notepad", "Word"]
        func macOrder() -> [String] {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            return NSApp.orderedWindows.filter(\.isVisible).map(\.title).filter(titles.contains)
        }
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("90", 400, 150, 360, 100, "Toast"), ("42", 0, 0, 640, 480, "Notepad"),
                        ("43", 50, 50, 640, 480, "Word")], foreground: "42", tokens: ["90": "pop=1"])
        XCTAssertEqual(macOrder(), ["Toast", "Notepad", "Word"], "the notification stays above the foreground window")
        rig.controller.leave()

        let topmost = try Rig(realWindows: true); defer { topmost.clean() }
        XCTAssertTrue(topmost.controller.enter())
        defer { topmost.controller.leave() }
        try topmost.answer([("50", 800, 0, 400, 300, "TaskMgr"), ("42", 0, 0, 640, 480, "Notepad"),
                            ("43", 50, 50, 640, 480, "Word")], foreground: "50")
        try topmost.log("BVAGENT WINCHANGED\n")
        try topmost.answer([("50", 800, 0, 400, 300, "TaskMgr"), ("43", 50, 50, 640, 480, "Word"),
                            ("42", 0, 0, 640, 480, "Notepad")], foreground: "43") // Alt+Tab to Word
        XCTAssertEqual(macOrder(), ["TaskMgr", "Word", "Notepad"], "Task Manager, always on top, stays above Word")
    }

    /// Found by review (real windows): with the Windows taskbar shown, listed first, a window Windows brought forward
    /// was made key and then stacked behind the taskbar's Mac window, which stayed where it was made: behind the
    /// library or another VM's window opened since, so the key window was hidden behind them.
    func testAWindowWindowsBringsForwardComesInFrontOfOtherMacWindowsWithTheTaskbar() throws {
        let restore = try makeBridgeVMActive(); defer { restore() }
        let titles: Set = ["Taskbar", "Calc", "Notepad", "Library"]
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        rig.controller.showTaskbar(true)
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        let bar = ("65730", 0, 827, 1440, 48, "Taskbar"), tokens = ["65730": "pop=1 bar=1"]
        let notepad = ("42", 0, 0, 640, 480, "Notepad"), calc = ("43", 700, 100, 400, 300, "Calc")
        try rig.answer([bar, notepad], foreground: "42", tokens: tokens)
        let library = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1200, height: 700), styleMask: [.titled],
                               backing: .buffered, defer: false)
        library.title = "Library"
        library.isReleasedWhenClosed = false
        library.makeKeyAndOrderFront(nil)
        defer { library.close() }
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([bar, calc, notepad], foreground: "43", tokens: tokens) // a click on Calc's taskbar button
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(try rig.macWindow("Calc").isKeyWindow)
        XCTAssertEqual(NSApp.orderedWindows.filter(\.isVisible).map(\.title).filter(titles.contains),
                       ["Taskbar", "Calc", "Notepad", "Library"], "the key window shows, the taskbar above it")
    }

    func testAListWhileAMacClickWaitsForOrderedInputCannotTakeFocusBack() throws {
        let rig = try Rig(); defer { rig.clean() }
        try rig.readyOrderedInput()
        XCTAssertTrue(rig.controller.enter()); defer { rig.controller.leave() }
        let a = ("42", 0, 0, 640, 480, "A"), b = ("43", 50, 50, 640, 480, "B"), c = ("44", 90, 90, 640, 480, "C")
        try rig.answer([a, b, c], foreground: "42")
        try XCTUnwrap(rig.factory.window("43")).act(.becameKey)
        rig.session.sendText("abc")
        let abc = try XCTUnwrap(rig.agent.last)
        try rig.log("BVAGENT WINCHANGED\n")
        rig.session.sendText("de")
        try XCTUnwrap(rig.factory.window("44")).act(.becameKey)
        try rig.inserted(abc, text: "abc")
        try rig.answer([b, a, c], foreground: "43")
        XCTAssertEqual(rig.factory.window("43")?.activations, 0)
        XCTAssertFalse(rig.agent.contains("WINFOCUS 44"))
        let de = try XCTUnwrap(rig.agent.last { $0.hasPrefix("TEXTINPUT ") })
        try rig.inserted(de, text: "de")
        XCTAssertTrue(rig.agent.contains("WINFOCUS 44"))
    }

    func testAPasteIntoAnExistingSystemDialogOnlyGoesToThatDialog() throws {
        for stays in [true, false] {
            let rig = try Rig(); defer { rig.clean() }
            XCTAssertTrue(rig.controller.enter()); defer { rig.controller.leave() }
            let editor = ("42", 0, 0, 640, 480, "Editor"), picker = ("90", 700, 100, 480, 240, "Picker")
            try rig.answer([editor], foreground: "42")
            try rig.log("BVAGENT WINCHANGED\n")
            try rig.answer([picker, editor], foreground: "90", tokens: ["90": "pop=1"])
            XCTAssertTrue(rig.session.sendDisplayInput(.text("한")))
            let paste = try XCTUnwrap(rig.session.legacyPaste.pending)
            try rig.log("BVAGENT CMD \(paste.command) exit=0\n\(paste.marker)\nBVAGENT END \(paste.command)\n")
            try rig.answer(stays ? [picker, editor] : [editor], foreground: stays ? "90" : "42", tokens: ["90": "pop=1"])
            XCTAssertEqual(rig.input.filter { $0.hasPrefix("KEY ") }, stays ? ["KEY ctrl+v"] : [])
        }
    }

    func testAWindowListOlderThanTheLastMacClickCannotStealItsInput() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter()); defer { rig.controller.leave() }
        let a = ("42", 0, 0, 640, 480, "A"), b = ("43", 50, 50, 640, 480, "B"), c = ("44", 90, 90, 640, 480, "C")
        try rig.answer([a, b, c], foreground: "42")
        try XCTUnwrap(rig.factory.window("43")).act(.becameKey)
        try rig.log("BVAGENT WINCHANGED\n")
        try XCTUnwrap(rig.factory.window("44")).act(.becameKey)
        XCTAssertTrue(rig.session.sendDisplayInput(.text("한")))
        try rig.answer([b, a, c], foreground: "43")
        XCTAssertNotNil(rig.session.legacyPaste.pending)
        XCTAssertEqual(rig.factory.window("43")?.activations, 0)
        try rig.answer([c, b, a], foreground: "44")
        XCTAssertNotNil(rig.session.legacyPaste.pending)
    }

    func testPasteReceiptBeforeWindowsReportsTheFocusChangeWaitsForTheCurrentTarget() throws {
        for front in ["42", "43", "90"] {
            let rig = try Rig(); defer { rig.clean() }
            XCTAssertTrue(rig.controller.enter()); defer { rig.controller.leave() }
            let editor = ("42", 0, 0, 640, 480, "Editor"), other = ("43", 50, 50, 640, 480, "Other")
            try rig.answer([editor, other], foreground: "42")
            XCTAssertTrue(rig.session.sendDisplayInput(.text("한")))
            XCTAssertTrue(rig.session.sendDisplayInput(.key("enter")))
            let paste = try XCTUnwrap(rig.session.legacyPaste.pending)
            try rig.log("BVAGENT CMD \(paste.command) exit=0\n\(paste.marker)\nBVAGENT END \(paste.command)\n")
            XCTAssertEqual(rig.input.filter { $0.hasPrefix("KEY ") }, [])
            XCTAssertEqual(rig.lists.count, 2, "a fresh foreground check, even before WINCHANGED")
            let picker = ("90", 200, 100, 480, 240, "Picker")
            try rig.answer([picker, other, editor], foreground: front, tokens: ["90": "pop=1"])
            XCTAssertNil(rig.session.legacyPaste.pending)
            XCTAssertEqual(rig.input.filter { $0.hasPrefix("KEY ") }, front == "42" ? ["KEY ctrl+v", "KEY enter"] : [])
        }
    }

    func testGuestFocusChangeAndPasteReceiptInOnePollDoNotPasteIntoTheNewWindow() throws {
        for clicked in [false, true] {
            let rig = try Rig(); defer { rig.clean() }
            XCTAssertTrue(rig.controller.enter())
            defer { rig.controller.leave() }
            let editor = ("42", 0, 0, 640, 480, "Editor"), other = ("43", 50, 50, 640, 480, "Other")
            try rig.answer([editor, other], foreground: "42")
            if clicked { rig.factory.window("43")?.act(.becameKey) }
            try rig.log("BVAGENT WINCHANGED\n")
            XCTAssertTrue(rig.session.sendDisplayInput(.text("한")))
            XCTAssertTrue(rig.session.sendDisplayInput(.key("enter")))
            let paste = try XCTUnwrap(rig.session.legacyPaste.pending)
            let reply = try rig.reply([other, editor], foreground: "43")
            try rig.log(reply + "BVAGENT CMD \(paste.command) exit=0\n\(paste.marker)\nBVAGENT END \(paste.command)\n")
            if clicked { try rig.answer([other, editor], foreground: "43") }
            XCTAssertNil(rig.session.legacyPaste.pending)
            XCTAssertEqual(rig.input.filter { $0.hasPrefix("KEY ") }, clicked ? ["KEY ctrl+v", "KEY enter"] : [])
        }
    }

    func testGuestFocusChangeDoesNotCommitUnconfirmedTextToTheNewWindow() throws {
        let restore = try makeBridgeVMActive(); defer { restore() }
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        try HvfFramebufferAvailabilityFixture.writeFrame(rig.root.appendingPathComponent("display.fb"))
        try rig.readyOrderedInput()
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        let editor = ("42", 0, 0, 640, 480, "Editor"), other = ("43", 50, 50, 640, 480, "Other")
        try rig.answer([editor], foreground: "42")
        let window = try rig.macWindow("Editor")
        XCTAssertTrue(window.isKeyWindow)
        let view = try XCTUnwrap(window.contentView as? FBLayerView)
        view.refreshFrame(at: 0)
        XCTAssertTrue(view.guestInputAvailable)
        HvfFramebufferAvailabilityFixture.mark(view)
        let sent = rig.agent.count

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([other, editor], foreground: "43")
        XCTAssertTrue(try rig.macWindow("Other").isKeyWindow)
        // The inactive test host can leave both windows key. Deliver the real resign notification.
        if window.isKeyWindow { window.resignKey() }
        rig.session.poll()
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(rig.agent.dropFirst(sent).filter { $0.hasPrefix("TEXTINPUT ") }, [])
    }

    /// The test process is no active GUI app: NSApp.isActive answers true until the returned closure runs.
    private func makeBridgeVMActive() throws -> () -> Void {
        _ = NSApplication.shared
        let selector = #selector(getter: NSApplication.isActive)
        let method = try XCTUnwrap(class_getInstanceMethod(NSApplication.self, selector))
        let original = method_getImplementation(method)
        let active: @convention(block) (AnyObject) -> Bool = { _ in true }
        method_setImplementation(method, imp_implementationWithBlock(active))
        return { method_setImplementation(method, original) }
    }

    /// An agent whose watch started (WINWATCH on answered OK) tells every change, so no list is asked for until one
    /// comes, even while nothing changes (an empty desktop after Windows starts); one that refused it gets the fallback.
    func testAStartedWatchNeedsNoFallbackList() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.log("BVAGENT WINWATCH on -> OK WINWATCH\n")
        try rig.answer([])
        rig.clock += 5; rig.session.poll()
        XCTAssertEqual(rig.lists.count, 1, "no fallback once the watch runs")
        try rig.log("BVAGENT WINCHANGED\n")
        XCTAssertEqual(rig.lists.count, 2)
        rig.controller.leave()

        let refused = rig.makeController()
        XCTAssertTrue(refused.enter())
        try rig.log("BVAGENT WINWATCH on -> ERR WINWATCH\n")
        try rig.answer([])
        rig.clock += 5; rig.session.poll()
        XCTAssertEqual(rig.lists.count, 4, "fallback while no watch runs")
        refused.leave()
    }

    /// A WINCHANGED that only moves shown windows moves their Mac windows and crops without a list; any other change,
    /// or a move of a window not shown here, lists the windows again.
    func testMovesOfShownWindowsNeedNoList() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("43", 700, 100, 300, 150, "Find"), ("42", 0, 0, 640, 480, "Notepad")], tokens: ["43": "own=42"])
        let notepad = try XCTUnwrap(rig.factory.window("42")), find = try XCTUnwrap(rig.factory.window("43"))
        XCTAssertEqual(rig.lists.count, 1)

        try rig.log("BVAGENT WINCHANGED at=1 move=42,10,20,300,200\n")
        XCTAssertEqual(rig.lists.count, 1, "no list for a move")
        XCTAssertEqual(notepad.frame, CGRect(x: 10, y: 655, width: 300, height: 200))
        XCTAssertEqual(notepad.window.guestFrame, CGRect(x: 10, y: 20, width: 300, height: 200), "its crop")
        XCTAssertEqual(find.updates, 1, "AppKit moved the owned window with its owner, Windows did not: put back")
        XCTAssertEqual(find.window.guestFrame, CGRect(x: 700, y: 100, width: 300, height: 150))
        XCTAssertEqual(rig.factory.made.count, 2, "moved, not made again")

        try rig.log("BVAGENT WINCHANGED at=2\n")
        XCTAssertEqual(rig.lists.count, 2, "a plain WINCHANGED lists the windows again")
        try rig.answer([("43", 700, 100, 300, 150, "Find"), ("42", 10, 20, 300, 200, "Notepad")], tokens: ["43": "own=42"])
        try rig.log("BVAGENT WINCHANGED at=3 move=99,0,0,100,100\n")
        XCTAssertEqual(rig.lists.count, 3, "a window not shown here is listed")
        rig.controller.leave()
    }

    /// Windows resizes a window from an invisible border around its visible frame (`outer=`): the Mac window and its
    /// crop take that border in, cut to the desktop, and the visible frame inside it is what the Mac window shows opaque.
    func testTheMacWindowTakesInWindowsResizeBorder() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("43", 0, 0, 1440, 875, "Word"), ("42", 100, 20, 640, 480, "Notepad")],
                       tokens: ["42": "outer=93,20,654,487", "43": "outer=-8,-8,1456,891"])
        let notepad = try XCTUnwrap(rig.factory.window("42")), word = try XCTUnwrap(rig.factory.window("43"))
        XCTAssertEqual(notepad.crop, CGRect(x: 93, y: 20, width: 654, height: 487), "the crop is the window rect")
        XCTAssertEqual(notepad.frame, CGRect(x: 93, y: 368, width: 654, height: 487), "so is the Mac window")
        XCTAssertEqual(notepad.window.guestFrame, CGRect(x: 100, y: 20, width: 640, height: 480),
                       "the visible frame: 7 px of border left, right and below it, none above")
        XCTAssertEqual(word.crop, CGRect(x: 0, y: 0, width: 1440, height: 875), "maximized: cut to the desktop")
        XCTAssertEqual(word.frame, CGRect(x: 0, y: 0, width: 1440, height: 875))

        try rig.log("BVAGENT WINCHANGED at=1 move=42,50,20,700,500 outer=42,43,20,714,507\n")
        XCTAssertEqual(rig.lists.count, 1, "a resize needs no list")
        XCTAssertEqual(notepad.crop, CGRect(x: 43, y: 20, width: 714, height: 507))
        XCTAssertEqual(notepad.frame, CGRect(x: 43, y: 348, width: 714, height: 507))
        XCTAssertEqual(notepad.window.guestFrame, CGRect(x: 50, y: 20, width: 700, height: 500))
        try rig.log("BVAGENT WINCHANGED at=2 move=42,-20,20,700,500 outer=42,-27,20,714,507\n")
        XCTAssertEqual(notepad.crop, CGRect(x: -20, y: 20, width: 707, height: 507),
                       "dragged past the desktop's left edge: the visible frame whole, the border on the desktop")
        rig.controller.leave()
    }

    /// The agent reads a moved window's frame as it writes the notice: a move before the list's reply in run.log is
    /// older than the list, one after it newer.
    func testMovesAndListsApplyInRunLogOrder() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("42", 0, 0, 640, 480, "Notepad")])
        let notepad = try XCTUnwrap(rig.factory.window("42"))

        try rig.log("BVAGENT WINCHANGED at=1\n")
        try rig.log("BVAGENT WINCHANGED at=2 move=42,5,5,640,480\n" + rig.reply([("42", 30, 40, 640, 480, "Notepad")]))
        XCTAssertEqual(notepad.window.guestFrame, CGRect(x: 30, y: 40, width: 640, height: 480), "the list is newer")

        try rig.log("BVAGENT WINCHANGED at=3\n")
        try rig.log(rig.reply([("42", 30, 40, 640, 480, "Notepad")]) + "BVAGENT WINCHANGED at=4 move=42,60,70,640,480\n")
        XCTAssertEqual(notepad.window.guestFrame, CGRect(x: 60, y: 70, width: 640, height: 480), "the move is newer")
        XCTAssertEqual(rig.lists.count, 3, "neither move asked for a list")
        rig.controller.leave()
    }

    /// The list is front first; when Windows brings the back window forward, the Mac windows swap too.
    func testTheMacStacksTheWindowsAsWindowsDoes() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("42", 0, 0, 640, 480, "Mail"), ("43", 50, 50, 640, 480, "Word")])
        let mail = try XCTUnwrap(rig.factory.window("42")), word = try XCTUnwrap(rig.factory.window("43"))
        XCTAssertEqual(word.behind, "42")
        XCTAssertNil(mail.behind)

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("43", 50, 50, 640, 480, "Word"), ("42", 0, 0, 640, 480, "Mail")])
        XCTAssertEqual(mail.behind, "43", "Word came to the front in Windows")
        XCTAssertEqual(rig.factory.made.count, 2, "reordered, not made again")
        rig.controller.leave()
    }

    /// Alt+Tab in Windows (or an app bringing itself forward) makes that window the Mac's key window, once per change.
    func testWindowsFocusMovesTheMacKeyWindow() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("42", 0, 0, 640, 480, "Mail"), ("43", 50, 50, 640, 480, "Word")], foreground: "42")
        let mail = try XCTUnwrap(rig.factory.window("42")), word = try XCTUnwrap(rig.factory.window("43"))
        XCTAssertEqual([mail.activations, word.activations], [1, 0])

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("42", 0, 0, 640, 480, "Mail"), ("43", 50, 50, 640, 480, "Word")], foreground: "42")
        XCTAssertEqual([mail.activations, word.activations], [1, 0], "an unchanged focus is not applied again")

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("43", 50, 50, 640, 480, "Word"), ("42", 0, 0, 640, 480, "Mail")], foreground: "43")
        XCTAssertEqual([mail.activations, word.activations], [1, 1])
        XCTAssertFalse(rig.agent.contains { $0.hasPrefix("WINFOCUS") }, "following Windows sends no WINFOCUS back")
        rig.controller.leave()
    }

    /// An app's splash screen closes as its main window opens, over Mail. AppKit makes another window key as the key one
    /// closes; told to Windows as a click there, that took the keys from the new main window and put it behind Mail.
    func testAKeyWindowClosingMovesNoFocusInWindows() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        let mailRow = ("42", 0, 0, 640, 480, "Mail")
        try rig.answer([("43", 50, 50, 300, 200, "Splash"), mailRow], foreground: "43")
        let mail = try XCTUnwrap(rig.factory.window("42")), splash = try XCTUnwrap(rig.factory.window("43"))
        splash.onClose = { mail.act(.becameKey) } // as AppKit does, before close returns

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("44", 20, 20, 800, 600, "Word"), mailRow], foreground: "44")
        XCTAssertTrue(splash.closed)
        XCTAssertFalse(rig.agent.contains { $0.hasPrefix("WINFOCUS") }, "\(rig.agent)")
        XCTAssertEqual(rig.factory.window("44")?.activations, 1)
        mail.act(.becameKey) // the user's click
        XCTAssertEqual(rig.agent.last, "WINFOCUS 42")
        rig.controller.leave()
    }

    /// The user starts Word and goes to Safari while it loads. Word opens in front in Windows; back in BridgeVM, AppKit
    /// makes Mail, the last key window, key again. That told Windows to put Mail in front of the new Word window.
    func testAnAppOpenedWhileAwayIsInFrontOnReturn() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        let mailRow = ("42", 0, 0, 640, 480, "Mail"), wordRow = ("43", 50, 50, 640, 480, "Word")
        let noteRow = ("44", 90, 90, 640, 480, "Notes")
        try rig.answer([mailRow, noteRow], foreground: "42")
        let mail = try XCTUnwrap(rig.factory.window("42")), notes = try XCTUnwrap(rig.factory.window("44"))
        func comeBack(to picked: FakeWindow) {
            picked.act(.becameKey)
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        func openWordWhileAway() throws -> FakeWindow {
            rig.factory.opensInactive = true // Safari is in front
            try rig.log("BVAGENT WINCHANGED\n")
            try rig.answer([wordRow, mailRow, noteRow], foreground: "43")
            rig.factory.opensInactive = false
            let word = try XCTUnwrap(rig.factory.window("43"))
            word.becomesKey = true
            return word
        }
        let word = try openWordWhileAway()
        let before = word.activations
        comeBack(to: mail)
        XCTAssertFalse(rig.agent.contains { $0.hasPrefix("WINFOCUS") }, "\(rig.agent)")
        XCTAssertEqual(word.activations, before + 1)
        mail.act(.becameKey) // later, the user's choice
        XCTAssertEqual(rig.agent.last, "WINFOCUS 42")

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([mailRow, noteRow], foreground: "42")
        _ = try openWordWhileAway()
        comeBack(to: notes) // not the one key before: the user picked it
        XCTAssertEqual(rig.agent.last, "WINFOCUS 44")
    }

    /// The Windows desktop is one Mac display's: a window taken to another one comes back, and the panel says why and
    /// moves App Windows there when asked.
    func testAWindowTakenToAnotherDisplayOffersToMoveAppWindowsThere() throws {
        _ = NSApplication.shared
        let wasActive = HvfAppWindowsNoticePanel.appIsActive
        HvfAppWindowsNoticePanel.appIsActive = { true }
        defer { HvfAppWindowsNoticePanel.appIsActive = wasActive }
        let rig = try Rig(); defer { rig.clean() }
        let beside = CGRect(x: 1440, y: 0, width: 1920, height: 1055)
        var used = CGRect(x: 0, y: 0, width: 1440, height: 875)
        rig.controller.screenDesktop = { HvfAppWindowsDesktop(visibleFrame: used, backingScale: 1, retina: nil) }
        rig.controller.otherDisplay = { point in
            guard beside.contains(point), used != beside else { return nil }
            return { used = beside }
        }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 100, 100, 640, 480, "Notepad")])
        func settle(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(2)
            while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        settle { rig.controller.notices != nil }
        let notices = try XCTUnwrap(rig.controller.notices), notepad = try XCTUnwrap(rig.factory.window("42"))

        notepad.act(.dragged(CGPoint(x: 700, y: 400)))
        XCTAssertNil(notices.offer.move, "on the same display")
        notepad.act(.moved(CGRect(x: 1800, y: 300, width: 640, height: 480)))
        XCTAssertEqual(rig.agent.last, "WINBOUNDS 42 800 95 640 480", "back on this display")
        settle { notices.panel.isVisible }
        XCTAssertTrue(notices.panel.isVisible)
        try XCTUnwrap(notices.offer.move)()
        XCTAssertEqual(rig.controller.desktop.visibleFrame, beside)
        XCTAssertEqual(rig.input.last, "RESIZE 1920x1055")
        XCTAssertEqual(notepad.frame.minX, 1540, "drawn there at once")
        settle { !notices.panel.isVisible }
        XCTAssertFalse(notices.panel.isVisible)
    }

    /// A title-bar drag tells where it ended (maybe on another display); a click that moved nothing does not.
    func testADragThatMovedTheWindowTellsWhereItEnded() throws {
        _ = NSApplication.shared
        let shown = CGRect(x: 100, y: 100, width: 640, height: 480), moved = shown.offsetBy(dx: 200, dy: 0)
        let guest = HvfAppWindow(id: "42", guestFrame: shown, title: "Dragged")
        var actions: [HvfAppWindowAction] = []
        let mac = HvfAppMacNSWindow(session: nil, window: guest, frame: shown, crop: shown, parent: nil) { actions.append($0) }
        defer { mac.close() }
        let window = try XCTUnwrap(NSApp.windows.last { $0.title == "Dragged" && $0.delegate === mac })
        func send(_ type: NSEvent.EventType, _ point: NSPoint) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        func drags() -> [HvfAppWindowAction] { actions.filter { if case .dragged = $0 { true } else { false } } }
        try send(.leftMouseDown, NSPoint(x: 50, y: 470))
        try send(.leftMouseUp, NSPoint(x: 50, y: 470))
        XCTAssertEqual(drags(), [])
        try send(.leftMouseDown, NSPoint(x: 50, y: 470))
        mac.update(guest, frame: moved, crop: moved) // Windows followed the drag
        try send(.leftMouseUp, NSPoint(x: 1500, y: 470))
        XCTAssertEqual(drags(), [.dragged(CGPoint(x: 1800, y: 570))])
    }

    /// A window minimized before App Windows opened has no picture yet: its Dock tile showed a corner of the desktop.
    func testAWindowFirstListedMinimizedHasNoDesktopPictureInTheDock() throws {
        _ = NSApplication.shared
        let guest = HvfAppWindow(id: "42", guestFrame: CGRect(x: -32000, y: -32000, width: 160, height: 28),
                                 title: "Mail", minimized: true)
        let mac = HvfAppMacNSWindow(session: nil, window: guest, frame: guest.guestFrame, crop: guest.guestFrame,
                                    parent: nil) { _ in }
        defer { mac.close() }
        let window = try XCTUnwrap(NSApp.windows.last { $0.title == "Mail" && $0.delegate === mac })
        XCTAssertNotNil(window.miniwindowImage)
        let shown = CGRect(x: 0, y: 0, width: 640, height: 480)
        mac.update(HvfAppWindow(id: "42", guestFrame: shown, title: "Mail"), frame: shown, crop: shown)
        XCTAssertNil(window.miniwindowImage, "its own picture once it shows")
    }

    /// Typed text joins the unsent typed text before it (HvfOrderedInputQueue.Event.absorbing), but never across a
    /// window verb held behind it: Notepad's "abc" is going in and "d" waits, the user picks Calculator (WINFOCUS 43
    /// held) and types "12" there. Joined, "d12" went into Notepad and WINFOCUS after it (the #1423 interrogation's
    /// repro). With Word picked and "w" typed between, both focus changes go, each before its own text.
    func testTextTypedAfterAFocusChangeNeverJoinsTextTypedBeforeIt() throws {
        func payload(_ line: String) -> String? {
            let fields = line.split(separator: " ")
            guard fields.first == "TEXTINPUT", fields.count >= 3, let data = Data(base64Encoded: String(fields[2]))
            else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        for word in [false, true] {
            let rig = try Rig(); defer { rig.clean() }
            try rig.readyOrderedInput()
            XCTAssertTrue(rig.controller.enter())
            try rig.answer([("42", 0, 0, 640, 480, "Notepad"), ("43", 700, 0, 300, 400, "Calculator"),
                            ("44", 50, 50, 640, 480, "Word")], foreground: "42")
            rig.session.sendText("abc")
            let abc = try XCTUnwrap(rig.agent.last)
            rig.session.sendText("d") // into Notepad, behind "abc"
            let sent = rig.agent.count
            if word {
                try XCTUnwrap(rig.factory.window("44")).act(.becameKey)
                rig.session.sendText("w")
            }
            try XCTUnwrap(rig.factory.window("43")).act(.becameKey)
            rig.session.sendText("12") // into Calculator
            var next = abc, order: [String] = []
            for _ in 0..<6 {
                try rig.inserted(next, text: payload(next) ?? "")
                let fresh = rig.agent.dropFirst(sent + order.count)
                order += fresh.map { line in payload(line).map { "text " + $0 } ?? line }
                guard let text = fresh.last(where: { $0.hasPrefix("TEXTINPUT ") }) else { break }
                next = text
            }
            XCTAssertEqual(order, word ? ["text d", "WINFOCUS 44", "text w", "WINFOCUS 43", "text 12"]
                                       : ["text d", "WINFOCUS 43", "text 12"], "Word between: \(word)")
            rig.controller.leave()
        }
    }

    /// Text typed into Notepad and still going in when the user picks another window on the Mac reaches Notepad:
    /// WINFOCUS waits for its receipt, only the newest of two focus changes goes, and text typed into the new window
    /// follows its WINFOCUS.
    /// Real Mac windows: Windows opening a dialog over Notepad, or closing it, while text typed into Notepad still waits
    /// for the agent leaves that text queued; it goes in after the receipt before it (a window's view coming or going
    /// is no input target change for the others).
    func testAWindowOpeningOrClosingKeepsTheInputQueuedForTheOthers() throws {
        _ = NSApplication.shared
        for opening in [true, false] {
            let rig = try Rig(realWindows: true); defer { rig.clean() }
            try rig.readyOrderedInput()
            XCTAssertTrue(rig.controller.enter())
            let notepad = ("42", 0, 0, 640, 480, "Notepad"), find = ("43", 100, 80, 300, 200, "Find")
            try rig.answer(opening ? [notepad] : [find, notepad], foreground: "42", tokens: ["43": "own=42"])
            rig.session.sendText("abc")
            let abc = try XCTUnwrap(rig.agent.last)
            rig.session.sendText("de")
            try rig.log("BVAGENT WINCHANGED\n")
            try rig.answer(opening ? [find, notepad] : [notepad], foreground: "42", tokens: ["43": "own=42"])
            XCTAssertEqual(rig.session.inputDriver.router.count, 2, "opening \(opening): nothing queued is dropped")
            let sent = rig.agent.count
            try rig.inserted(abc, text: "abc")
            let next = try XCTUnwrap(rig.agent.dropFirst(sent).first { $0.hasPrefix("TEXTINPUT ") })
            let payload = try XCTUnwrap(Data(base64Encoded: String(next.split(separator: " ")[2])))
            XCTAssertEqual(String(decoding: payload, as: UTF8.self), "de", "opening \(opening)")
            rig.controller.leave()
        }
    }

    /// Real Mac windows: the mouse button is down in Notepad (its press went in, the Mac's mouse-up has not come) when
    /// Windows opens a dialog: no release goes to Windows before that mouse-up.
    func testAButtonHeldInOneAppWindowStaysDownWhenAnotherOpens() throws {
        _ = NSApplication.shared
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        try rig.readyOrderedInput()
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("42", 0, 0, 640, 480, "Notepad")], foreground: "42")
        let size = CGSize(width: 1440, height: 875)
        rig.session.sendPointerPress(location: CGPoint(x: 100, y: 100), viewSize: size, imageSize: size)
        let press = try XCTUnwrap(rig.agent.last)
        let action = try XCTUnwrap(Data(base64Encoded: String(press.split(separator: " ")[2])))
        try rig.inserted(press, event: .pointer(String(decoding: action, as: UTF8.self)))
        let sent = rig.agent.count
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("43", 100, 80, 300, 200, "Find"), ("42", 0, 0, 640, 480, "Notepad")], foreground: "42",
                       tokens: ["43": "own=42"])
        XCTAssertEqual(rig.agent.dropFirst(sent).filter { $0.hasPrefix("POINTERINPUT ") }, [], "no release before the mouse-up")
        rig.controller.leave()
    }

    /// Found live: ⌘M and Window › Minimize did nothing to an app window (a borderless window has no minimize button,
    /// and AppKit's performMiniaturize gives up without one). Now the Mac window minimizes and so does Windows'.
    func testMinimizeOnTheMacMinimizesTheWindowsWindow() throws {
        _ = NSApplication.shared
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 0, 0, 640, 480, "Notepad")], foreground: "42")
        let window = try rig.macWindow("Notepad")
        let sent = rig.agent.count
        window.performMiniaturize(nil)
        let deadline = Date().addingTimeInterval(3)
        while !window.isMiniaturized || !rig.agent.contains("WINMIN 42"), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(window.isMiniaturized, "the Mac window minimized")
        XCTAssertEqual(Array(rig.agent.dropFirst(sent)), ["WINMIN 42"], "and Windows was told to minimize it")
    }

    /// Found by review: Window › Minimize All minimized the Windows taskbar's Mac window too, into the Dock, and asked
    /// Windows to minimize its taskbar. A popup (the taskbar, a flyout, a notification) is no app window to minimize.
    func testMinimizeAllLeavesTheTaskbar() throws {
        _ = NSApplication.shared
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        rig.controller.showTaskbar(true)
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("65730", 0, 827, 1440, 48, "Taskbar"), ("42", 0, 0, 640, 480, "Notepad")], foreground: "42",
                       tokens: ["65730": "pop=1 bar=1"])
        let bar = try rig.macWindow("Taskbar"), notepad = try rig.macWindow("Notepad")
        let sent = rig.agent.count
        NSApp.miniaturizeAll(nil)
        let deadline = Date().addingTimeInterval(3)
        while !notepad.isMiniaturized || !rig.agent.contains("WINMIN 42"), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(notepad.isMiniaturized)
        XCTAssertFalse(bar.isMiniaturized, "the taskbar stays")
        XCTAssertEqual(Array(rig.agent.dropFirst(sent)), ["WINMIN 42"], "Windows minimizes the app window only")
    }

    /// Found by review: File › Close was greyed out for an app window, and performClose did nothing to it either.
    /// Windows is asked to close it; the Mac window stays until Windows' goes (it may ask to save).
    func testCloseOnTheMacAsksWindowsToCloseTheWindow() throws {
        _ = NSApplication.shared
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 0, 0, 640, 480, "Notepad")], foreground: "42")
        let window = try rig.macWindow("Notepad")
        let close = NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        XCTAssertTrue(window.validateMenuItem(close), "File › Close is not greyed out")
        let sent = rig.agent.count
        window.performClose(nil)
        XCTAssertEqual(Array(rig.agent.dropFirst(sent)), ["WINCLOSE 42"])
        XCTAssertTrue(window.isVisible, "until Windows closes it")
    }

    /// Found live: Window › Center (and any Mac window manager) moved an app window on the Mac while Windows kept the
    /// window where it was, until Windows next moved it. A move or resize the Mac makes is now told to Windows
    /// (WINBOUNDS, the visible frame) once it settles; Windows' own moves are not told back, nor are an owned window's.
    func testAMoveTheMacMakesIsToldToWindows() throws {
        _ = NSApplication.shared
        let delay = HvfAppMacNSWindow.reportDelay
        HvfAppMacNSWindow.reportDelay = 0.02
        defer { HvfAppMacNSWindow.reportDelay = delay }
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        // Small windows low on the rig's 1x desktop: a hosted runner's screen is small, and AppKit keeps a real window
        // on it.
        try rig.answer([("43", 200, 600, 200, 100, "Find"), ("42", 100, 500, 320, 240, "Notepad")], foreground: "42",
                       tokens: ["43": "own=42"])
        let notepad = try rig.macWindow("Notepad")
        let find = try rig.macWindow("Find")
        XCTAssertEqual(notepad.frame, CGRect(x: 100, y: 135, width: 320, height: 240), "the 1x desktop of the rig")
        var sent = rig.agent.count
        // The report waits for the frame to settle (a main-queue delay): wait for the verbs a check expects, as a
        // hosted runner under the thread sanitizer can take longer than the delay (CI on main, #1444), then a moment
        // for any extra; a check that expects none waits that moment only.
        func verbs(_ expected: Int = 0) -> [String] {
            let deadline = Date().addingTimeInterval(3)
            while rig.agent.count - sent < expected, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            let new = Array(rig.agent.dropFirst(sent)); sent = rig.agent.count; return new
        }

        // Window › Center animates: the frames on its way are not told, the one it settles at is.
        for x in stride(from: 120, through: 300, by: 45) { notepad.setFrameOrigin(NSPoint(x: x, y: 95)) }
        XCTAssertEqual(verbs(1), ["WINBOUNDS 42 300 540 320 240"])
        notepad.setFrame(NSRect(x: 300, y: 35, width: 420, height: 300), display: false) // wider and taller, same top
        XCTAssertEqual(verbs(1), ["WINBOUNDS 42 300 540 420 300"])

        // Windows moves it (its own drag, or the WINBOUNDS above): the Mac window follows and tells nothing back.
        try rig.log("BVAGENT WINCHANGED move=42,50,400,320,240\n")
        XCTAssertEqual(notepad.frame, CGRect(x: 50, y: 235, width: 320, height: 240))
        XCTAssertEqual(verbs(), [], "Windows' own move is not told back")
        find.setFrameOrigin(NSPoint(x: 10, y: 10))
        XCTAssertEqual(verbs(), [], "an owned window follows its owner and Windows only")
    }

    /// Found live: Window › Move & Resize › Left (Fill, other Mac tiling) moved an app window but kept its size,
    /// as AppKit resizes only a resizable window. An app window Windows lets the user resize (`resize=1`) is resizable
    /// on the Mac too (its new size goes to Windows, above); a fixed dialog, a popup or a maximized window only moves.
    func testAWindowWindowsLetsResizeIsResizableOnTheMac() throws {
        _ = NSApplication.shared
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("45", 150, 520, 260, 160, "Properties"), ("44", 300, 300, 200, 100, "Search"),
                        ("43", 200, 600, 200, 100, "Run"), ("42", 100, 500, 320, 240, "Notepad")], foreground: "42",
                       tokens: ["45": "own=42 resize=1", "44": "pop=1 resize=1", "42": "resize=1"])
        XCTAssertTrue(try rig.macWindow("Notepad").styleMask.contains(.resizable))
        XCTAssertFalse(try rig.macWindow("Run").styleMask.contains(.resizable), "a dialog of fixed size")
        XCTAssertFalse(try rig.macWindow("Search").styleMask.contains(.resizable), "a popup")
        // An owned window Windows shows on its taskbar (WS_EX_APPWINDOW) with a sizing border comes with resize=1 too,
        // but its Mac window is a child of its owner's and moves with it.
        let owned = try rig.macWindow("Properties")
        XCTAssertNotNil(owned.parent)
        XCTAssertFalse(owned.styleMask.contains(.resizable), "an owned window")
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("42", 0, 0, 1440, 827, "Notepad")], foreground: "42") // maximized: no resize=1
        XCTAssertFalse(try rig.macWindow("Notepad").styleMask.contains(.resizable), "maximized in Windows")
    }

    /// Found live: AppKit keeps the last few points inside a resizable window's edge for a resize of its own, and gives
    /// a borderless window's view no mouse-down there: Windows' own resize border went dead. A press there still
    /// reaches Windows, and the window stays resizable for Window › Move & Resize.
    func testAPressAtTheEdgeOfAResizableAppWindowReachesWindows() throws {
        _ = NSApplication.shared
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 100, 500, 320, 240, "Notepad")], foreground: "42", tokens: ["42": "resize=1"])
        let notepad = try rig.macWindow("Notepad")
        XCTAssertTrue(notepad.styleMask.contains(.resizable))
        // The view takes the focus on a press (FBLayerView.mouseDown) before it sends the press to Windows.
        notepad.makeFirstResponder(nil)
        notepad.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: notepad.frame.width - 1, y: notepad.frame.height / 2),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: notepad.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        XCTAssertTrue(notepad.firstResponder === notepad.contentView, "the press reached the view")
        XCTAssertTrue(notepad.styleMask.contains(.resizable))
    }

    /// Found live: Window › Move & Resize › Top Left made Calculator shorter than Windows lets it be. Windows kept its
    /// minimum height and said so, the Mac window followed, and macOS then put the window it had just tiled back at its
    /// tile once more: the Mac window stayed shorter than Windows' window. It ends at Windows' frame.
    func testAMacResizeWindowsDoesNotTakeEndsAtWindowsFrame() throws {
        _ = NSApplication.shared
        let delays = (HvfAppMacNSWindow.reportDelay, HvfAppMacNSWindow.answerWait)
        (HvfAppMacNSWindow.reportDelay, HvfAppMacNSWindow.answerWait) = (0.02, 0.2)
        defer { (HvfAppMacNSWindow.reportDelay, HvfAppMacNSWindow.answerWait) = delays }
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 100, 500, 320, 240, "Calculator")], foreground: "42", tokens: ["42": "resize=1"])
        let calculator = try rig.macWindow("Calculator")
        XCTAssertEqual(calculator.frame, CGRect(x: 100, y: 135, width: 320, height: 240))
        func run(until done: () -> Bool) {
            let deadline = Date().addingTimeInterval(3)
            while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }

        let tile = NSRect(x: 0, y: 175, width: 320, height: 200) // at the left, 40 points shorter, same top
        let asked = "WINBOUNDS 42 0 500 320 200"
        calculator.setFrame(tile, display: false)
        run { rig.agent.contains(asked) }
        XCTAssertTrue(rig.agent.contains(asked))
        // Windows moves it but keeps its height, and says so: the Mac window follows. Then macOS tiles it once more,
        // and the Mac asks again; Windows answers and leaves the window as it is.
        try rig.log("BVAGENT \(asked) -> OK WINBOUNDS\nBVAGENT WINCHANGED move=42,0,500,320,240\n")
        XCTAssertEqual(calculator.frame, CGRect(x: 0, y: 135, width: 320, height: 240))
        calculator.setFrame(tile, display: false)
        run { rig.agent.filter { $0 == asked }.count == 2 }
        try rig.log("BVAGENT \(asked) -> OK WINBOUNDS\n")
        run { calculator.frame != tile }
        XCTAssertEqual(calculator.frame, CGRect(x: 0, y: 135, width: 320, height: 240), "where Windows has it")
    }

    /// Found by review: the Mac window went back to Windows' frame `answerWait` after the Mac asked, before Windows
    /// had answered (a move held behind typed text, a slow guest), and a second Mac move made just before that undid
    /// itself and never went. Only Windows' answer starts the wait, and a new move cancels it.
    func testAMacMoveIsUndoneOnlyAfterWindowsAnswered() throws {
        _ = NSApplication.shared
        let delays = (HvfAppMacNSWindow.reportDelay, HvfAppMacNSWindow.answerWait)
        (HvfAppMacNSWindow.reportDelay, HvfAppMacNSWindow.answerWait) = (0.02, 0.2)
        defer { (HvfAppMacNSWindow.reportDelay, HvfAppMacNSWindow.answerWait) = delays }
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 100, 500, 320, 240, "Notepad")], foreground: "42", tokens: ["42": "resize=1"])
        let notepad = try rig.macWindow("Notepad")
        func run(for seconds: TimeInterval, until done: () -> Bool = { false }) {
            let deadline = Date().addingTimeInterval(seconds)
            while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }

        let left = NSRect(x: 0, y: 95, width: 360, height: 280), right = NSRect(x: 400, y: 95, width: 360, height: 280)
        notepad.setFrame(left, display: false)
        run(for: 3) { rig.agent.contains("WINBOUNDS 42 0 500 360 280") }
        run(for: 0.6) // no answer yet: three times answerWait
        XCTAssertEqual(notepad.frame, left, "Windows has not answered")

        try rig.log("BVAGENT WINBOUNDS 42 0 500 360 280 -> OK WINBOUNDS\nBVAGENT WINCHANGED move=42,0,500,360,280\n")
        run(for: 0.1)
        notepad.setFrame(right, display: false) // before the first answer's wait is over
        run(for: 3) { rig.agent.contains("WINBOUNDS 42 400 500 360 280") }
        XCTAssertTrue(rig.agent.contains("WINBOUNDS 42 400 500 360 280"), "the second move goes")
        run(for: 0.6)
        XCTAssertEqual(notepad.frame, right, "not undone while Windows has not answered it")
    }

    /// Found by review: a press polls the session (ordered input) inside the window's sendEvent, and may read a list
    /// that says Windows maximized the window; the press then made the window resizable again all the same, and Move &
    /// Resize resized a window Windows has maximized. The list has the last word.
    func testAListReadDuringAPressHasTheLastWordOnResizing() throws {
        _ = NSApplication.shared
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        try rig.readyOrderedInput()
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 100, 500, 320, 240, "Notepad")], foreground: "42", tokens: ["42": "resize=1"])
        let notepad = try rig.macWindow("Notepad")
        let view = try XCTUnwrap(notepad.contentView as? FBLayerView)
        XCTAssertTrue(notepad.styleMask.contains(.resizable))
        try rig.log("BVAGENT WINCHANGED\n") // Windows maximized it: a list is asked for; its answer waits in run.log
        let maximized = try rig.reply([("42", 0, 0, 1440, 827, "Notepad")], foreground: "42") // no resize=1
        let log = try FileHandle(forWritingTo: rig.root.appendingPathComponent("run.log"))
        try log.seekToEnd()
        try log.write(contentsOf: Data(maximized.utf8))
        try log.close()
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        view.show(try XCTUnwrap(context.makeImage()), guestSize: CGSize(width: 1440, height: 875)) // a frame came
        notepad.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: notepad.frame.width / 2, y: notepad.frame.height / 2),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: notepad.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        // Its size only: where AppKit keeps a window this tall depends on the screen (a hosted runner's is small).
        XCTAssertEqual(notepad.frame.size, CGSize(width: 1440, height: 827), "the list was read in the press")
        XCTAssertFalse(notepad.styleMask.contains(.resizable), "maximized in Windows")
    }

    /// Found by review, then live with Edge: Windows maximizing or restoring the window that has the focus tells only
    /// that it moved, so a window restored from maximized stayed fixed on the Mac (Move & Resize only moved it) and a
    /// maximized one stayed resizable. A size change asks for a list once the moves settle; its rows say which.
    func testAWindowWindowsMaximizesOrRestoresAsksForAList() throws {
        _ = NSApplication.shared
        let delay = HvfAppWindowsController.relistDelay
        HvfAppWindowsController.relistDelay = 0.05
        defer { HvfAppWindowsController.relistDelay = delay }
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 0, 0, 1440, 875, "Notepad")], foreground: "42") // maximized: no resize=1
        let notepad = try rig.macWindow("Notepad")
        XCTAssertFalse(notepad.styleMask.contains(.resizable))
        func listAsked(after count: Int) -> Bool {
            let deadline = Date().addingTimeInterval(3)
            while rig.lists.count == count, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return rig.lists.count > count
        }

        var lists = rig.lists.count
        try rig.log("BVAGENT WINCHANGED at=1 move=42,100,500,320,240 outer=42,93,500,334,247\n") // restored
        XCTAssertTrue(listAsked(after: lists), "restored: a list")
        try rig.answer([("42", 100, 500, 320, 240, "Notepad")], foreground: "42", tokens: ["42": "resize=1"])
        XCTAssertTrue(notepad.styleMask.contains(.resizable))

        lists = rig.lists.count
        try rig.log("BVAGENT WINCHANGED at=2 move=42,0,0,1440,875\n") // maximized again
        XCTAssertTrue(listAsked(after: lists), "maximized: a list")
        try rig.answer([("42", 0, 0, 1440, 875, "Notepad")], foreground: "42")
        XCTAssertFalse(notepad.styleMask.contains(.resizable))

        lists = rig.lists.count
        try rig.log("BVAGENT WINCHANGED at=3 move=42,10,0,1440,875\n") // only moved
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(rig.lists.count, lists, "a move alone asks for no list")
    }

    func testMovingABorderedWindowToTheOtherDisplayKeepsItsMacFrame() throws {
        let rig = try Rig(); defer { rig.clean() }
        rig.session.config.virtioGpu2d = true
        rig.session.config.secondDisplay = true
        rig.session.guestSecondDisplay = true
        rig.controller.secondDesktop = {
            .init(visibleFrame: CGRect(x: -1440, y: 0, width: 1440, height: 875), backingScale: 1, retina: nil)
        }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 100, 50, 400, 300, "Editor"), ("43", 1540, 0, 300, 400, "Notes")], foreground: "42",
                       tokens: ["42": "outer=93,50,414,307 d2=1440,0,1440,875"])
        let editor = try XCTUnwrap(rig.factory.window("42"))
        let requested = editor.frame.offsetBy(dx: -1440, dy: 0)
        editor.act(.moved(requested))
        XCTAssertEqual(rig.agent.last, "WINBOUNDS 42 1540 50 400 300")
        try rig.log("BVAGENT WINCHANGED move=42,1540,50,400,300 outer=42,1533,50,414,307\n")
        XCTAssertEqual(editor.window.display, .second)
        XCTAssertEqual(editor.frame, requested)
        XCTAssertEqual(editor.activations, 1)

        // Switch the first display to Retina and move back: seven points now span fourteen pixels.
        rig.session.config.retinaResolution = true
        rig.session.displayResizeSettingChanged()
        try rig.answer([("42", 2980, 50, 400, 300, "Editor")], foreground: "42",
                       tokens: ["42": "outer=2973,50,414,307 d2=2880,0,1440,875"])
        editor.act(.moved(editor.frame.offsetBy(dx: 1440, dy: 0)))
        XCTAssertEqual(rig.agent.last, "WINBOUNDS 42 200 100 400 300")
    }

    func testADeferredResizeDoesNotFollowAWindowThroughMinimizeOrClose() throws {
        for closed in [false, true] {
            let rig = try Rig(); defer { rig.clean() }
            try rig.readyOrderedInput()
            XCTAssertTrue(rig.controller.enter())
            defer { rig.controller.leave() }
            let first = ("42", 100, 50, 400, 300, "Editor"), second = ("43", 700, 0, 300, 400, "Notes")
            try rig.answer([first, second], foreground: "42", tokens: ["42": "resize=1", "43": "resize=1"])
            let editor = try XCTUnwrap(rig.factory.window("42")), notes = try XCTUnwrap(rig.factory.window("43"))
            XCTAssertTrue(rig.session.sendKey("left"))
            let key = try XCTUnwrap(rig.agent.last)
            editor.act(.moved(editor.frame.insetBy(dx: 10, dy: 10)))
            notes.act(.moved(notes.frame.insetBy(dx: 15, dy: 15)))
            XCTAssertEqual(rig.agent.last, key)

            try rig.log("BVAGENT WINCHANGED\n")
            try rig.answer(closed ? [second] : [second, first], foreground: "43", tokens: ["42": "min=1", "43": "resize=1"])
            XCTAssertEqual(editor.closed, closed)
            XCTAssertEqual(editor.window.minimized, !closed)
            XCTAssertEqual(notes.activations, 1)
            if !closed {
                try rig.log("BVAGENT WINCHANGED\n")
                try rig.answer([("42", 120, 80, 500, 350, "Editor"), second], foreground: "42",
                               tokens: ["42": "resize=1", "43": "resize=1"])
                XCTAssertEqual(editor.crop, CGRect(x: 120, y: 80, width: 500, height: 350))
                XCTAssertEqual(editor.activations, 2)
            }
            try rig.inserted(key, event: .key("left"))
            XCTAssertEqual(rig.agent.filter { $0.hasPrefix("WINBOUNDS ") }, ["WINBOUNDS 43 715 15 270 370"], "closed=\(closed)")
            XCTAssertFalse(rig.agent.contains { $0.hasPrefix("WINFOCUS ") })
        }
    }

    func testRetinaChangeDropsOnlyMovesHeldInTheOldDesktopPixels() throws {
        let rig = try Rig(); defer { rig.clean() }
        try rig.readyOrderedInput()
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 100, 50, 400, 300, "Editor"), ("43", 700, 0, 300, 400, "Notes")], foreground: "42")
        let editor = try XCTUnwrap(rig.factory.window("42")), notes = try XCTUnwrap(rig.factory.window("43"))
        rig.session.sendText("abc")
        let text = try XCTUnwrap(rig.agent.last)
        XCTAssertTrue(text.hasPrefix("TEXTINPUT "))
        editor.act(.moved(editor.frame.offsetBy(dx: 20, dy: -10)))
        notes.act(.becameKey)
        XCTAssertTrue(rig.session.sendKey("enter"))
        notes.act(.moved(notes.frame.offsetBy(dx: 10, dy: -10)))
        XCTAssertEqual(rig.agent.last, text, "Window actions and key wait for the text receipt")

        rig.session.config.virtioGpu2d = true
        rig.session.config.retinaResolution = true
        rig.session.displayResizeSettingChanged()
        XCTAssertEqual(rig.input.last, "RESIZE 2880x1750@200")
        try rig.answer([("42", 200, 100, 800, 600, "Editor"), ("43", 1400, 0, 600, 800, "Notes")])
        editor.act(.moved(editor.frame.offsetBy(dx: 20, dy: -10)))
        let desktop = rig.controller.desktop
        rig.controller.useDesktop(desktop) // reasserting the screen or changing just its origin keeps the new move
        rig.controller.useDesktop(.init(visibleFrame: desktop.visibleFrame.offsetBy(dx: -1440, dy: 0),
                                       backingScale: 2, retina: true))
        XCTAssertEqual(rig.session.inputDriver.router.count, 2)
        XCTAssertFalse(rig.agent.contains { $0.hasPrefix("WINBOUNDS ") })
        let sent = rig.agent.count
        try rig.inserted(text, text: "abc")
        let key = try XCTUnwrap(rig.agent.last)
        XCTAssertTrue(key.hasPrefix("KEYINPUT "))
        XCTAssertEqual(Array(rig.agent.dropFirst(sent)), ["WINFOCUS 43", key])
        try rig.inserted(key, event: .key("enter"))
        XCTAssertEqual(rig.agent.filter { $0.hasPrefix("WINBOUNDS ") }, ["WINBOUNDS 42 240 120 800 600"])
        XCTAssertEqual(rig.session.inputDriver.router.count, 0)
    }

    func testPixelMappingChangeAtTheSameGuestSizeDropsOnlyTheOldMove() throws {
        let rig = try Rig(); defer { rig.clean() }
        try rig.readyOrderedInput()
        rig.session.config.virtioGpu2d = true
        rig.session.config.retinaResolution = true
        let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        rig.controller.useDesktop(.init(visibleFrame: screen, backingScale: 1, retina: true))
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 100, 100, 400, 300, "Editor")])
        let editor = try XCTUnwrap(rig.factory.window("42"))
        rig.session.sendText("abc")
        let text = try XCTUnwrap(rig.agent.last)
        editor.act(.moved(editor.frame.offsetBy(dx: 20, dy: 0)))
        let small = CGRect(x: 0, y: 0, width: 800, height: 500)
        rig.controller.useDesktop(.init(visibleFrame: small, backingScale: 2, retina: true))
        XCTAssertEqual(rig.input.suffix(2), ["RESIZE 1600x1000@100", "RESIZE 1600x1000@200"])
        try rig.answer([("42", 200, 200, 800, 600, "Editor")])
        try rig.inserted(text, text: "abc")
        XCTAssertEqual(rig.agent.filter { $0.hasPrefix("WINBOUNDS ") }, [])
        editor.act(.moved(editor.frame.offsetBy(dx: 20, dy: 0)))
        XCTAssertEqual(rig.agent.last, "WINBOUNDS 42 240 200 800 600")
    }

    func testSmallerDesktopDropsAnUnsentMoveButNotOneAlreadySent() throws {
        let rig = try Rig(); defer { rig.clean() }
        try rig.readyOrderedInput()
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 100, 100, 640, 480, "Editor")])
        let editor = try XCTUnwrap(rig.factory.window("42"))
        editor.act(.moved(editor.frame.offsetBy(dx: 10, dy: 0)))
        let sent = "WINBOUNDS 42 110 100 640 480"
        XCTAssertEqual(rig.agent.last, sent)
        rig.session.sendText("abc")
        let text = try XCTUnwrap(rig.agent.last)
        editor.act(.moved(editor.frame.offsetBy(dx: 700, dy: 0))) // x=800 fits only the old desktop
        rig.controller.useDesktop(.init(visibleFrame: CGRect(x: 80, y: 0, width: 1360, height: 875),
                                       backingScale: 2, retina: nil))
        XCTAssertEqual(rig.input.last, "RESIZE 1360x875")
        try rig.inserted(text, text: "abc")
        XCTAssertEqual(rig.agent.filter { $0.hasPrefix("WINBOUNDS ") }, [sent])
        try rig.log("BVAGENT \(sent) -> OK WINBOUNDS\n")
        XCTAssertEqual(editor.answers, 1, "Windows still answers the earlier move")
    }

    /// Found by review: a move the Mac makes back to where Windows last listed the window still goes (the list is stale
    /// until Windows answers the move before it), one of a window Windows minimized does not, one off this desktop
    /// (another display) keeps the window on it, and a move still held behind typed text is dropped on leaving App
    /// Windows (its pixels are not the VM window's).
    func testMacMovesGoNewestFirstOnThisDesktopAndNotAfterLeaving() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("42", 100, 100, 640, 480, "Notepad"), ("43", 0, 0, 160, 28, "Paint")], foreground: "42",
                       tokens: ["43": "min=1"])
        let notepad = try XCTUnwrap(rig.factory.window("42"))
        let placed = notepad.frame
        var sent = rig.agent.count
        func verbs() -> [String] { let new = Array(rig.agent.dropFirst(sent)); sent = rig.agent.count; return new }
        notepad.act(.moved(placed.offsetBy(dx: 200, dy: -100)))
        notepad.act(.moved(placed))
        XCTAssertEqual(verbs(), ["WINBOUNDS 42 300 200 640 480", "WINBOUNDS 42 100 100 640 480"])
        rig.factory.window("43")?.act(.moved(CGRect(x: 500, y: 500, width: 160, height: 28)))
        XCTAssertEqual(verbs(), [], "Windows minimized it")
        notepad.act(.moved(placed.offsetBy(dx: 1600, dy: 0)))
        XCTAssertEqual(verbs(), ["WINBOUNDS 42 800 100 640 480"], "kept on the 1440-wide desktop")

        try rig.readyOrderedInput()
        rig.session.sendText("abc")
        notepad.act(.moved(placed.offsetBy(dx: 10, dy: 0)))
        XCTAssertEqual(verbs().filter { $0.hasPrefix("WINBOUNDS") }, [], "held behind the typed text")
        rig.controller.leave()
        let abc = try XCTUnwrap(rig.agent.last { $0.hasPrefix("TEXTINPUT ") })
        try rig.inserted(abc, text: "abc")
        XCTAssertEqual(rig.agent.filter { $0.hasPrefix("WINBOUNDS 42 110 ") }, [], "not sent after leaving")
    }

    /// In App Windows the VM window is hidden, and with it its sheets: Virtual Machine > Settings…, Show Open Windows
    /// and All Apps… open in a window of their own instead, one at a time, and their Close closes it.
    func testTheVMWindowSheetsOpenInAWindowOfTheirOwnInAppWindows() throws {
        _ = NSApplication.shared
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        let display = HvfDisplayWindowState(session: rig.session)
        display.perform(.windows)
        XCTAssertNil(display.sheet, "not a sheet of the hidden VM window")
        let shown = try XCTUnwrap(display.detachedSheet, "Show Open Windows opens a window")
        XCTAssertTrue(shown.isVisible)
        XCTAssertEqual(shown.title, "Open Windows")
        display.perform(.allApps)
        XCTAssertTrue(display.detachedSheet === shown, "one at a time, as sheets")
        XCTAssertNil(display.sheet)

        display.closeDetachedSheet()
        XCTAssertFalse(shown.isVisible)
        XCTAssertNil(shown.contentViewController, "its views went, as a closed sheet's do")
        XCTAssertNil(display.detachedSheet)

        rig.session.keyboardDraft.text = "a line\nanother line"
        display.show(.sendText)
        XCTAssertEqual(display.detachedSheet?.title, "Send Text to Windows")
        XCTAssertNil(display.sheet)
        display.closeDetachedSheet()
        XCTAssertEqual(rig.session.keyboardDraft.text, "a line\nanother line")

        // Settings registers as an open sheet while shown (Start waits for it) and no longer once closed.
        display.show(.settings)
        let settings = try XCTUnwrap(display.detachedSheet)
        XCTAssertEqual(settings.title, "Settings")
        settings.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(rig.session.openSettingsSheets.count, 1, "shown")
        display.closeDetachedSheet()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(rig.session.openSettingsSheets.count, 0, "closed: Start is not held by a sheet no one sees")

        rig.controller.leave()
        display.perform(.windows)
        XCTAssertEqual(display.sheet, .windows, "the VM window's own sheet again")
        XCTAssertNil(display.detachedSheet)
    }

    /// Settings open on the VM window as App Windows enters stays in sight, in a window of its own, with one draft.
    func testASheetOpenAsAppWindowsEntersMovesToAWindowOfItsOwn() throws {
        try XCTSkipIf(NSScreen.main == nil, "no screen to size the guest desktop")
        let rig = try Rig(); defer { rig.clean() }
        let saved = HvfAppWindowsController.makeFactory
        defer { HvfAppWindowsController.makeFactory = saved }
        let factory = rig.factory
        HvfAppWindowsController.makeFactory = { _ in factory }
        let placement = HvfDisplayWindowPlacement(config: rig.session.config)
        defer {
            UserDefaults.standard.removeObject(forKey: placement.appWindowsKey)
            UserDefaults.standard.removeObject(forKey: placement.fullScreenKey)
        }
        let controller = HvfDisplayWindowController(session: rig.session, title: "Windows 11")
        defer { controller.close() }
        let vmWindow = try XCTUnwrap(controller.window)
        vmWindow.orderFront(nil)
        let display = controller.state
        func settle(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(10)
            while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        display.show(.settings)
        settle { vmWindow.attachedSheet != nil && rig.session.openSettingsSheets.count == 1 }
        XCTAssertNotNil(vmWindow.attachedSheet)

        // Hidden with the sheet still on it, the window kept the sheet and its draft now and then, on a busy Mac.
        var endedInSight: Bool?
        let ended = NotificationCenter.default.addObserver(forName: NSWindow.didEndSheetNotification, object: vmWindow,
                                                           queue: nil) { _ in
            MainActor.assumeIsolated { endedInSight = vmWindow.isVisible }
        }
        defer { NotificationCenter.default.removeObserver(ended) }
        display.toggleAppWindows() // as the mode entering by itself after a wait
        settle { display.detachedSheet != nil && rig.session.openSettingsSheets.count == 1 }
        XCTAssertEqual(endedInSight, true, "the sheet closes before the VM window hides")
        XCTAssertFalse(vmWindow.isVisible)
        XCTAssertNil(vmWindow.attachedSheet, "no sheet left on the hidden VM window")
        XCTAssertEqual(display.detachedSheet?.title, "Settings")
        let window = display.detachedSheet
        display.show(.settings)
        XCTAssertTrue(display.detachedSheet === window, "the same window")
        XCTAssertEqual(rig.session.openSettingsSheets.count, 1, "one Settings draft")
        display.closeDetachedSheet()
    }

    func testFocusWaitsForInputTypedBeforeIt() throws {
        let rig = try Rig(); defer { rig.clean() }
        try rig.readyOrderedInput()
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("42", 0, 0, 640, 480, "Notepad"), ("43", 700, 0, 300, 400, "Calculator"),
                        ("44", 50, 50, 640, 480, "Word")], foreground: "42")
        rig.session.sendText("abc")
        let text = try XCTUnwrap(rig.agent.last)
        XCTAssertTrue(text.hasPrefix("TEXTINPUT "))
        let sent = rig.agent.count
        try XCTUnwrap(rig.factory.window("44")).act(.becameKey)
        try XCTUnwrap(rig.factory.window("43")).act(.becameKey)
        rig.session.sendText("12") // typed into Calculator
        rig.session.poll()
        XCTAssertEqual(Array(rig.agent.dropFirst(sent)), [], "nothing goes ahead of Notepad's text still going in")

        try rig.inserted(text, text: "abc")
        let after = Array(rig.agent.dropFirst(sent))
        XCTAssertEqual(after.filter { $0.hasPrefix("WINFOCUS") }, ["WINFOCUS 43"], "the newest focus, once")
        XCTAssertEqual(after.count, 2)
        XCTAssertEqual(after.first, "WINFOCUS 43")
        XCTAssertTrue(after.last?.hasPrefix("TEXTINPUT ") == true, "Calculator's text after its focus")
        rig.controller.leave()
    }

    /// Real Mac windows: the VM window is hidden in App Windows, so while the VM is paused each app window shows its
    /// paused overlay (dimmed, Resume) over the visible frame, not Windows' see-through resize border; a popup none.
    func testAPausedVMShowsResumeInItsAppWindows() throws {
        _ = NSApplication.shared
        let rig = try Rig(); defer { rig.clean() }
        let outer = CGRect(x: 0, y: 0, width: 656, height: 488)
        let notepad = HvfAppMacNSWindow(session: rig.session, window: HvfAppWindow(id: "42",
            guestFrame: CGRect(x: 8, y: 0, width: 640, height: 480), title: "Notepad", outerFrame: outer),
            frame: outer, crop: outer, parent: nil) { _ in }
        defer { notepad.close() }
        let menuFrame = CGRect(x: 600, y: 30, width: 200, height: 120)
        let menu = HvfAppMacNSWindow(session: rig.session, window: HvfAppWindow(id: "44", guestFrame: menuFrame,
            title: "", owner: "42", popup: true), frame: menuFrame, crop: menuFrame, parent: nil) { _ in }
        defer { menu.close() }
        XCTAssertNil(notepad.pausedOverlay)

        rig.session.pause = .paused
        let overlay = try XCTUnwrap(notepad.pausedOverlay, "paused: Resume over the app window")
        XCTAssertEqual(overlay.frame, CGRect(x: 8, y: 0, width: 640, height: 480), "the visible frame only")
        XCTAssertNil(menu.pausedOverlay, "a popup gets none")

        let view = try XCTUnwrap(notepad.view), window = try XCTUnwrap(view.window)
        XCTAssertTrue(window.makeFirstResponder(overlay), "keyboard focus on Resume")
        XCTAssertEqual(rig.session.requestResume(), .requested)
        XCTAssertTrue(overlay.superview === view, "wait for the guest acknowledgement")
        rig.session.pauseReported("BVPAUSE resumed")
        XCTAssertNil(notepad.pausedOverlay)
        XCTAssertNil(overlay.superview)
        XCTAssertTrue(window.firstResponder === view, "typing should go back to Windows without a click")

        rig.session.pause = .paused
        let field = NSTextField()
        view.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let focused = try XCTUnwrap(window.firstResponder)
        rig.session.pause = .running
        XCTAssertTrue(window.firstResponder === focused, "do not take focus from another control")
    }

    /// Real Mac windows: Finder files dropped on an app window go to the guest desktop, which App Windows hides along
    /// with the VM window and its copy notice: the notice shows at the bottom of that app window until it goes. Clicks
    /// go to Windows but on a failed notice's capsule (its close button), as in the VM window.
    func testADropOnAnAppWindowShowsItsNoticeThere() throws {
        _ = NSApplication.shared
        let rig = try Rig(); defer { rig.clean() }
        let outer = CGRect(x: 0, y: 0, width: 656, height: 488)
        let notepad = HvfAppMacNSWindow(session: rig.session, window: HvfAppWindow(id: "42",
            guestFrame: CGRect(x: 8, y: 0, width: 640, height: 480), title: "Notepad", outerFrame: outer),
            frame: outer, crop: outer, parent: nil) { _ in }
        defer { notepad.close() }
        let view = try XCTUnwrap(notepad.view)
        func hit(_ point: CGPoint) -> NSView? { view.hitTest(view.convert(point, to: view.superview)) }
        let file = rig.root.appendingPathComponent("example.txt")
        try Data("x".utf8).write(to: file)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects([file as NSURL]))
        XCTAssertNil(notepad.dropNotice)

        XCTAssertTrue(view.acceptFileDrop(from: pasteboard))
        let progress = try XCTUnwrap(notepad.dropNotice, "the drop's notice shows in the window it was dropped on")
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(hit(CGPoint(x: progress.frame.midX, y: progress.frame.midY)) === view, "a progress notice takes no click")

        rig.session.markStopped() // the copy ends with the run; a drop now is refused with a notice that stays until closed
        XCTAssertNil(notepad.dropNotice)
        XCTAssertFalse(view.acceptFileDrop(from: pasteboard))
        let notice = try XCTUnwrap(notepad.dropNotice)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(notice.frame.midX, 328, accuracy: 0.5, "centred on the visible frame")
        XCTAssertEqual(notice.frame.maxY, 468, accuracy: 0.5, "12 pt above its bottom")
        XCTAssertGreaterThan(notice.frame.width, 0)
        XCTAssertLessThan(notice.frame.height, 120, "the notice's own size")
        XCTAssertTrue(hit(CGPoint(x: notice.frame.midX, y: notice.frame.midY))?.isDescendant(of: notice) == true,
                      "a failed notice's capsule takes clicks")
        // Clicks in the gap below it or away from it still go to Windows.
        XCTAssertTrue(hit(CGPoint(x: 328, y: 474)) === view, "the gap below the capsule takes no click")
        XCTAssertTrue(hit(CGPoint(x: 300, y: 40)) === view)
        rig.session.fileDrops.dismiss()
        XCTAssertNil(notepad.dropNotice, "and goes with it")
        XCTAssertNil(notice.superview)
    }

    /// Save As (owned by Notepad) and a menu (a popup of it) open as children of Notepad's Mac window, and close with it.
    func testOwnedWindowsAreChildrenOfTheirOwnersAndCloseWithThem() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("46", 10, 30, 100, 100, "ComboLBox"), ("44", 600, 30, 200, 120, "#32768"),
                        ("43", 100, 80, 500, 400, "Save As"), ("42", 0, 0, 640, 480, "Notepad")],
                       foreground: "43", tokens: ["46": "own=42 pop=1", "44": "own=42 pop=1", "43": "own=42"])
        XCTAssertNil(rig.factory.window("46"), "a popup inside its owner is already in the owner's crop")
        let notepad = try XCTUnwrap(rig.factory.window("42"))
        let saveAs = try XCTUnwrap(rig.factory.window("43")), menu = try XCTUnwrap(rig.factory.window("44"))
        XCTAssertNil(notepad.owner)
        XCTAssertTrue(saveAs.owner === notepad, "the dialog is a child of its owner's Mac window")
        XCTAssertTrue(menu.owner === notepad)
        XCTAssertEqual([saveAs.window.popup, menu.window.popup], [false, true])
        XCTAssertEqual(saveAs.frame, CGRect(x: 100, y: 395, width: 500, height: 400), "its own crop")
        XCTAssertEqual(saveAs.activations, 1, "Windows' foreground dialog becomes the key window")
        XCTAssertNil(saveAs.behind, "a child is not restacked as a top-level window")
        let sent = rig.agent.count
        saveAs.act(.becameKey)
        XCTAssertEqual(Array(rig.agent.dropFirst(sent)), ["WINFOCUS 43"])

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("43", 100, 80, 500, 400, "Save As"), ("45", 50, 50, 640, 480, "Word")],
                       tokens: ["43": "own=42"])
        XCTAssertTrue(notepad.closed && menu.closed)
        XCTAssertTrue(saveAs.closed, "it closes with its owner")
        XCTAssertEqual(rig.factory.made.count, 4, "not made again without its owner")
        rig.controller.leave()
    }

    /// Start (Windows' foreground, a popup of no app window, listed first) opens above the app windows as a window of its
    /// own that is never made key, and closes when Start does.
    func testAShellFlyoutOpensAboveTheAppWindowsNeverKeyAndClosesWithIt() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        let apps = [("42", 0, 0, 640, 480, "Notepad"), ("43", 50, 50, 640, 480, "Word")]
        try rig.answer(apps, foreground: "42")
        let notepad = try XCTUnwrap(rig.factory.window("42")), word = try XCTUnwrap(rig.factory.window("43"))
        XCTAssertEqual(notepad.activations, 1)

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("90", 400, 150, 640, 720, "Start")] + apps, foreground: "90", tokens: ["90": "pop=1"])
        let start = try XCTUnwrap(rig.factory.window("90"))
        XCTAssertTrue(start.window.popup)
        XCTAssertNil(start.owner, "a window of its own, not a child of an app window's")
        XCTAssertEqual(start.frame, CGRect(x: 400, y: 5, width: 640, height: 720))
        XCTAssertEqual([notepad.behind, word.behind], ["90", "42"], "the app windows are ordered behind it")
        XCTAssertNil(start.behind)
        XCTAssertEqual([start.activations, notepad.activations, word.activations], [0, 1, 0],
                       "a foreground flyout is never made key, and the key app window stays key")

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer(apps, foreground: "42")
        XCTAssertTrue(start.closed)
        XCTAssertFalse(notepad.closed || word.closed)
        XCTAssertEqual(start.activations, 0)
        XCTAssertEqual(rig.factory.made.count, 3)
        rig.controller.leave()
    }

    /// The user clicks another Mac app while Start is open: Windows closes Start, as its front app window gets the
    /// focus. A system dialog that has the keys (listed the same way) and an app window in front are left alone.
    func testStartClosesWhenAnotherMacAppIsUsed() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        let rows = [("90", 400, 150, 640, 720, "Start"), ("42", 0, 0, 640, 480, "Mail")]
        func leaveBridgeVM(exe: String) throws -> [String] {
            let sent = rig.agent.count + 1 // the list
            try rig.log("BVAGENT WINCHANGED\n")
            try rig.answer(rows, foreground: "90", tokens: ["90": "exe=\(Data(exe.utf8).base64EncodedString()) pop=1"])
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            return Array(rig.agent.dropFirst(sent))
        }
        try rig.answer([rows[1]], foreground: "42")
        XCTAssertEqual(try leaveBridgeVM(exe: "PickerHost.exe"), [])
        XCTAssertEqual(try leaveBridgeVM(exe: "StartMenuExperienceHost.exe"), ["WINFOCUS 42"])
        rig.controller.leave()
    }

    /// Found by review: with two VMs in App Windows, a window Windows brought forward in VM A became the Mac's key
    /// window, but the Virtual Machine menu (and Control-Command-C) still acted on VM B, whose window was key before:
    /// a window made key by following Windows did not tell, as a click does.
    func testAWindowMadeKeyByWindowsMovesTheVirtualMachineMenuHere() throws {
        let rig = try Rig(); defer { rig.clean() }
        var keyWindows = 0
        rig.controller.onKeyWindow = { keyWindows += 1 }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 0, 0, 640, 480, "Mail"), ("43", 50, 50, 640, 480, "Word")], foreground: "42")
        XCTAssertEqual(keyWindows, 1)
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("42", 0, 0, 640, 480, "Mail"), ("43", 50, 50, 640, 480, "Word")], foreground: "42")
        XCTAssertEqual(keyWindows, 1, "an unchanged focus tells nothing")
        try XCTUnwrap(rig.factory.window("43")).becomesKey = false // BridgeVM is not the active app
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("43", 50, 50, 640, 480, "Word"), ("42", 0, 0, 640, 480, "Mail")], foreground: "43")
        XCTAssertEqual(keyWindows, 1, "a window that did not become key tells nothing")
    }

    /// The app's real window becomes key only while BridgeVM is the active app; an XCTest process is not, so a window
    /// Windows brings forward leaves the Virtual Machine menu where it was.
    func testAWindowWindowsBringsForwardWhileBridgeVMIsInactiveMovesNoMenu() throws {
        _ = NSApplication.shared
        let rig = try Rig(realWindows: true); defer { rig.clean() }
        var keyWindows = 0
        rig.controller.onKeyWindow = { keyWindows += 1 }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        XCTAssertFalse(NSApp.isActive)
        try rig.answer([("42", 0, 0, 640, 480, "Mail"), ("43", 50, 50, 640, 480, "Word")], foreground: "42")
        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("43", 50, 50, 640, 480, "Word"), ("42", 0, 0, 640, 480, "Mail")], foreground: "43")
        XCTAssertEqual(keyWindows, 0)
    }

    func testReversingAMinimizeOrRestoreBeforeTheNextWindowList() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        let mail = ("42", 0, 0, 640, 480, "Mail")
        try rig.answer([mail], foreground: "42")
        let window = try XCTUnwrap(rig.factory.window("42"))
        let sent = rig.agent.count
        window.act(.miniaturize)
        window.act(.becameKey) // the Dock makes it key before restoring it
        window.act(.deminiaturize)
        XCTAssertEqual(Array(rig.agent.dropFirst(sent)), ["WINMIN 42", "WINRESTORE 42"])

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([mail], tokens: ["42": "min=1"])
        let minimized = rig.agent.count
        window.act(.deminiaturize)
        window.act(.miniaturize)
        XCTAssertEqual(Array(rig.agent.dropFirst(minimized)), ["WINRESTORE 42", "WINMIN 42"])

        rig.controller.leave()
        XCTAssertTrue(window.closed)
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([mail], foreground: "42") // restored on the Windows desktop
        let reopened = try XCTUnwrap(rig.factory.window("42"))
        let back = rig.agent.count
        reopened.act(.miniaturize)
        XCTAssertEqual(Array(rig.agent.dropFirst(back)), ["WINMIN 42"], "the old request does not follow the window")
    }

    func testMacWindowActionsSendVerbs() throws {
        let rig = try Rig(); defer { rig.clean() }
        var keyWindows = 0
        rig.controller.onKeyWindow = { keyWindows += 1 }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("42", 0, 0, 640, 480, "Mail"), ("43", 50, 50, 640, 480, "Word")])
        let mail = try XCTUnwrap(rig.factory.window("42"))
        let sent = rig.agent.count
        mail.act(.becameKey)
        mail.act(.close)
        mail.act(.miniaturize)
        XCTAssertEqual(Array(rig.agent.dropFirst(sent)), ["WINFOCUS 42", "WINCLOSE 42", "WINMIN 42"])
        XCTAssertEqual(keyWindows, 1)
        XCTAssertFalse(mail.closed, "it closes when Windows closes it")

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("42", -32000, -32000, 160, 28, "Mail"), ("43", 50, 50, 640, 480, "Word")])
        XCTAssertTrue(mail.window.minimized)
        let afterList = rig.agent.count
        mail.act(.miniaturize) // the Mac window following the guest
        // Restored from the Window menu or its Dock tile: AppKit makes it key before it is restored. Windows refuses
        // the foreground to a minimized window (ERR WINFOCUS, found live); the restore brings it forward.
        mail.act(.becameKey)
        mail.act(.deminiaturize)
        XCTAssertEqual(Array(rig.agent.dropFirst(afterList)), ["WINRESTORE 42"])

        try rig.log("BVAGENT WINCHANGED\n")
        try rig.answer([("43", 50, 50, 640, 480, "Word")])
        XCTAssertTrue(mail.closed)
        let afterClose = rig.agent.count
        mail.act(.becameKey)
        XCTAssertEqual(rig.agent.count, afterClose, "a closed window sends nothing")
        rig.controller.leave()
    }

    /// Windows restarting itself (an update) ends the mode while Windows starts, in the VM window, and the mode comes
    /// back once Guest Tools runs again; until then the menu offers Leave, which keeps the VM window.
    /// Measured live: a Windows window dragged in App Windows cost the app half a core. Each of App Windows' lines in
    /// run.log (dozens a second) went into the VM's Guest Tools activity feed, so every view of the VM (the library, its
    /// menus) was drawn again for each, and Guest Tools' own messages were pushed out of the feed.
    func testAppWindowsTrafficStaysOutOfTheActivityFeed() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        try rig.answer([("42", 0, 0, 640, 480, "Notepad")], foreground: "42")
        var changes = 0
        let watch = rig.session.objectWillChange.sink { changes += 1 }
        defer { watch.cancel() }
        let before = rig.session.events.count
        for x in 1...20 {
            try rig.log("BVAGENT WINCHANGED at=\(x) move=42,\(x),0,640,480\n"
                        + "BVAGENT WINBOUNDS 42 \(x) 0 640 480 -> OK WINBOUNDS\n")
        }
        XCTAssertEqual(try XCTUnwrap(rig.factory.window("42")).frame.minX, 20, "the moves still move the window")
        XCTAssertEqual(rig.session.events.count, before)
        XCTAssertEqual(changes, 0, "nothing drawn again for App Windows' lines")
        XCTAssertFalse(rig.session.events.contains { $0.displayText.hasPrefix("BVAGENT WIN") }, "the list neither")
        try rig.log("BVAGENT SERVICE alive t=9\n")
        XCTAssertEqual(rig.session.events.count, before + 1, "Guest Tools' own lines still go in")
        // Found by review: a failed answer is worth seeing, and out of App Windows the diagnostics box's own WINLIST or
        // SHELLBAR answers belong in the feed.
        try rig.log("BVAGENT WINWATCH on -> ERR WINWATCH\r\n")
        XCTAssertTrue(rig.session.events.last?.displayText.hasPrefix("BVAGENT WINWATCH on -> ERR WINWATCH") == true)
        rig.controller.leave()
        try rig.log("BVAGENT SHELLBAR show -> OK SHELLBAR\n")
        XCTAssertEqual(rig.session.events.last?.displayText, "BVAGENT SHELLBAR show -> OK SHELLBAR")
    }

    func testAWindowsRestartEndsTheModeUntilGuestToolsRunsAgain() throws {
        let rig = try Rig(); defer { rig.clean() }
        let saved = HvfAppWindowsController.makeFactory
        defer { HvfAppWindowsController.makeFactory = saved }
        let factory = rig.factory
        HvfAppWindowsController.makeFactory = { _ in factory }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("42", 0, 0, 640, 480, "Mail")])
        try rig.log(HvfGuestResetRecord.processRecreation + "\n")
        XCTAssertFalse(rig.controller.isActive)
        XCTAssertNil(rig.session.appWindows)
        XCTAssertTrue(try XCTUnwrap(rig.factory.window("42")).closed)
        XCTAssertEqual(rig.vmWindow.calls.last?.shown, true)
        XCTAssertEqual(rig.input.last, "RESIZE 1280x800")
        XCTAssertFalse(rig.agent.contains("SHELLBAR show"), "no agent to tell until Windows starts again")
        XCTAssertFalse(HvfAppWindowsController.canEnter(rig.session))
        let state = HvfVirtualMachineMenuState(session: rig.session)
        XCTAssertTrue(state.appWindowsOn && state.appWindowsAvailable, "Leave while Windows starts")

        let lists = rig.lists.count
        try rig.log("BVAGENT READY host=test t=4\nBVAGENT SERVICE start t=5\n")
        XCTAssertTrue(rig.controller.isActive)
        XCTAssertTrue(rig.session.appWindows === rig.controller)
        XCTAssertEqual(rig.lists.count, lists + 1)
        XCTAssertEqual(rig.vmWindow.calls.last?.shown, false)
        try rig.answer([("43", 0, 0, 640, 480, "Mail")])
        XCTAssertFalse(try XCTUnwrap(rig.factory.window("43")).closed)

        // The run ending while Windows starts drops the wait.
        try rig.log(HvfGuestResetRecord.processRecreation + "\n")
        XCTAssertNotNil(rig.session.appWindowsPending)
        rig.session.markStopped()
        XCTAssertNil(rig.session.appWindowsPending)
        XCTAssertFalse(rig.controller.isActive)
    }

    /// Guest Tools restarting in the same Windows (an update after a restart, a crash) keeps the mode: the new agent
    /// hides the taskbar and watches the windows again, and a list replaces the one the old agent never answered.
    func testAGuestToolsRestartKeepsTheModeAndSetsTheNewAgentUp() throws {
        let rig = try Rig(); defer { rig.clean() }
        var notices: [String] = []
        rig.controller.onNotice = { notices.append($0) }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("42", 0, 0, 640, 480, "Mail")])
        try rig.log("BVAGENT WINCHANGED\n")
        let unanswered = try XCTUnwrap(rig.lists.last)
        let before = rig.agent.count
        try rig.log("BVAGENT re-READY host=test t=6\n")
        XCTAssertTrue(rig.controller.isActive)
        XCTAssertTrue(rig.session.appWindows === rig.controller)
        XCTAssertEqual(Array(rig.agent.dropFirst(before).prefix(2)), ["SHELLBAR hide", "WINWATCH on"])
        XCTAssertNotEqual(rig.lists.last, unanswered)
        XCTAssertFalse(try XCTUnwrap(rig.factory.window("42")).closed)
        XCTAssertEqual(rig.vmWindow.calls.last?.shown, false, "the VM window stays hidden")
        try rig.answer([("42", 10, 0, 640, 480, "Mail"), ("43", 0, 0, 320, 240, "Notes")])
        XCTAssertFalse(try XCTUnwrap(rig.factory.window("43")).closed)
        XCTAssertEqual(notices, [])

        rig.session.markStopped()
        XCTAssertFalse(rig.controller.isActive)
        XCTAssertNil(rig.session.appWindows)
        XCTAssertNil(rig.session.appWindowsPending)
    }

    /// Enter keeps App Windows for the VM: a new window for it (the VM started again) waits for Guest Tools and enters
    /// the mode, unless it reopens in full screen. Leave, even while the mode waits, forgets it.
    func testTheVMKeepsAppWindowsForItsNextWindowUntilLeft() throws {
        try XCTSkipIf(NSScreen.main == nil, "no screen to size the guest desktop")
        let saved = HvfAppWindowsController.makeFactory
        defer { HvfAppWindowsController.makeFactory = saved }
        let entering = try Rig(); defer { entering.clean() }
        let placement = HvfDisplayWindowPlacement(config: entering.session.config)
        defer {
            UserDefaults.standard.removeObject(forKey: placement.appWindowsKey)
            UserDefaults.standard.removeObject(forKey: placement.fullScreenKey)
        }
        placement.appWindows = false
        UserDefaults.standard.set(false, forKey: placement.fullScreenKey)
        var factory = entering.factory
        HvfAppWindowsController.makeFactory = { _ in factory }
        HvfDisplayWindowState(session: entering.session).resumeRememberedAppWindows()
        XCTAssertNil(entering.session.appWindowsPending, "never entered: the VM window")
        HvfDisplayWindowState(session: entering.session).toggleAppWindows()
        XCTAssertNotNil(entering.session.appWindows)
        XCTAssertTrue(placement.appWindows, "Enter is kept for the VM")

        let next = try Rig(); defer { next.clean() }
        factory = next.factory
        let display = HvfDisplayWindowState(session: next.session)
        display.resumeRememberedAppWindows()
        let pending = try XCTUnwrap(next.session.appWindowsPending)
        XCTAssertTrue(HvfVirtualMachineMenuState(session: next.session).appWindowsOn, "Leave while it waits")
        next.session.poll()
        XCTAssertTrue(pending.isActive, "entered once Guest Tools runs")
        XCTAssertTrue(next.session.appWindows === pending)
        XCTAssertEqual(next.lists.count, 1)

        let waiting = try Rig(); defer { waiting.clean() }
        factory = waiting.factory
        let left = HvfDisplayWindowState(session: waiting.session)
        left.resumeRememberedAppWindows()
        XCTAssertNotNil(waiting.session.appWindowsPending)
        left.toggleAppWindows()
        XCTAssertNil(waiting.session.appWindowsPending)
        XCTAssertFalse(placement.appWindows, "Leave forgets it")

        // The VM stopped in App Windows and its window stayed open: Start again resumes the mode as well.
        placement.appWindows = true
        let restarted = try Rig(); defer { restarted.clean() }
        factory = restarted.factory
        let window = HvfDisplayWindowController(session: restarted.session, title: "Windows 11")
        defer { window.close() }
        restarted.session.markStopped()
        XCTAssertNil(restarted.session.appWindowsPending, "stopped: nothing to wait for")
        XCTAssertTrue(restarted.session.attachToRunningVM()) // a new run in the open window; it polls at once
        restarted.session.poll()
        XCTAssertTrue(restarted.session.appWindows?.isActive == true, "entered once Guest Tools runs")

        UserDefaults.standard.set(true, forKey: placement.fullScreenKey)
        let fullScreen = try Rig(); defer { fullScreen.clean() }
        HvfDisplayWindowState(session: fullScreen.session).resumeRememberedAppWindows()
        XCTAssertNil(fullScreen.session.appWindowsPending, "a window reopening in full screen stays the VM window")
    }

    /// Open Display asked for by name (the library's dashboard or command palette) while App Windows runs or waits
    /// for Guest Tools: the VM window, and the mode is forgotten for the VM's next window, as Leave does; waiting, it
    /// would hide the window just asked for. Quitting and the Dock show the VM window without forgetting it.
    func testOpenDisplayByNameForgetsAppWindows() throws {
        try XCTSkipIf(NSScreen.main == nil, "no screen to size the guest desktop")
        let saved = HvfAppWindowsController.makeFactory
        defer { HvfAppWindowsController.makeFactory = saved }
        let rig = try Rig(); defer { rig.clean() }
        let placement = HvfDisplayWindowPlacement(config: rig.session.config)
        defer { UserDefaults.standard.removeObject(forKey: placement.appWindowsKey) }
        func vmWindows(_ session: HvfEngineSession) -> [HvfDisplayWindowController] {
            NSApp.windows.compactMap { $0.windowController as? HvfDisplayWindowController }
                .filter { $0.state.session === session }
        }
        var factory = rig.factory
        HvfAppWindowsController.makeFactory = { _ in factory }
        placement.appWindows = false
        HvfDisplayWindowController.present(session: rig.session, title: "Windows 11")
        defer { vmWindows(rig.session).forEach { $0.close() } }
        let display = try XCTUnwrap(vmWindows(rig.session).first).state
        display.toggleAppWindows()
        XCTAssertTrue(placement.appWindows)
        HvfDisplayWindowController.present(session: rig.session, title: "Windows 11") // quitting, the Dock
        XCTAssertNil(rig.session.appWindows, "the VM window shows")
        XCTAssertTrue(placement.appWindows, "not asked for by name: kept")

        display.toggleAppWindows()
        XCTAssertNotNil(rig.session.appWindows)
        HvfDisplayWindowController.open(session: rig.session, title: "Windows 11")
        XCTAssertNil(rig.session.appWindows, "the VM window shows")
        XCTAssertFalse(placement.appWindows, "asked for by name: forgotten")

        // A new window for a VM left in App Windows waits for Guest Tools to enter it again.
        placement.appWindows = true
        let waiting = try Rig(); defer { waiting.clean() }
        factory = waiting.factory
        HvfDisplayWindowController.present(session: waiting.session, title: "Windows 11")
        defer { vmWindows(waiting.session).forEach { $0.close() } }
        XCTAssertNotNil(waiting.session.appWindowsPending)
        HvfDisplayWindowController.open(session: waiting.session, title: "Windows 11")
        XCTAssertNil(waiting.session.appWindowsPending, "waiting, it would hide the window just asked for")
        XCTAssertFalse(placement.appWindows)
        waiting.session.poll()
        XCTAssertNil(waiting.session.appWindows, "Guest Tools runs: the VM window stays")
        XCTAssertEqual(vmWindows(waiting.session).count, 1)

        // Found live: a running VM left in App Windows whose window is not open (BridgeVM opened again, a VM started
        // from the command line) has App Windows neither on nor waiting; Open Display brought App Windows back.
        placement.appWindows = true
        let notOpen = try Rig(); defer { notOpen.clean() }
        factory = notOpen.factory
        HvfDisplayWindowController.open(session: notOpen.session, title: "Windows 11")
        defer { vmWindows(notOpen.session).forEach { $0.close() } }
        XCTAssertNil(notOpen.session.appWindowsPending, "App Windows does not wait to come back")
        XCTAssertFalse(placement.appWindows)
        notOpen.session.poll()
        XCTAssertNil(notOpen.session.appWindows, "Guest Tools runs: the VM window stays")
        XCTAssertEqual(vmWindows(notOpen.session).count, 1)
    }

    func testMenuItemFollowsTheSession() throws {
        let rig = try Rig(); defer { rig.clean() }
        let saved = HvfAppWindowsController.makeFactory
        defer { HvfAppWindowsController.makeFactory = saved }
        HvfAppWindowsController.makeFactory = nil
        XCTAssertFalse(HvfVirtualMachineMenuState(session: rig.session).appWindowsAvailable, "no Mac windows to show yet")
        let factory = rig.factory
        HvfAppWindowsController.makeFactory = { _ in factory }
        var state = HvfVirtualMachineMenuState(session: rig.session)
        XCTAssertTrue(state.appWindowsAvailable)
        XCTAssertFalse(state.appWindowsOn)
        XCTAssertTrue(rig.controller.enter())
        state = HvfVirtualMachineMenuState(session: rig.session)
        XCTAssertTrue(state.appWindowsOn && state.appWindowsAvailable)
        rig.session.pause = .paused
        XCTAssertTrue(HvfVirtualMachineMenuState(session: rig.session).appWindowsAvailable, "Leave stays available")
        rig.controller.leave()
        XCTAssertFalse(HvfVirtualMachineMenuState(session: rig.session).appWindowsAvailable, "paused")
    }

    /// After a Windows restart whose Guest Tools refuses the window watch, the app windows still follow Windows.
    func testAModeBackAfterAWindowsRestartListsUntilTheNewWatchRuns() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        try rig.log("BVAGENT WINWATCH on -> OK WINWATCH\n")
        try rig.answer([])
        try rig.log(HvfGuestResetRecord.processRecreation + "\nBVAGENT READY host=test t=4\nBVAGENT SERVICE start t=5\n")
        XCTAssertTrue(rig.controller.isActive)
        try rig.log("BVAGENT WINWATCH on -> ERR WINWATCH\n")
        try rig.answer([])
        let lists = rig.lists.count
        rig.clock += 5; rig.session.poll()
        XCTAssertEqual(rig.lists.count, lists + 1, "the old Windows' watch is gone: fallback lists")
        rig.controller.leave()
    }

    /// The VM window made full screen while App Windows waits for Windows to start stays on screen when Guest Tools runs.
    func testAWaitingModeEndsWhenTheVMWindowGoesFullScreen() throws {
        _ = NSApplication.shared
        let rig = try Rig(); defer { rig.clean() }
        let window = HvfDisplayWindowController(session: rig.session, title: "Windows 11")
        defer { window.close() }
        XCTAssertTrue(rig.controller.enter())
        try rig.log(HvfGuestResetRecord.processRecreation + "\n")
        XCTAssertNotNil(rig.session.appWindowsPending)
        window.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification, object: window.window))
        try rig.log("BVAGENT READY host=test t=4\nBVAGENT SERVICE start t=5\n")
        XCTAssertFalse(rig.controller.isActive, "never over a full-screen VM window")
        XCTAssertEqual(rig.vmWindow.calls.last?.shown, true)
    }

    /// A VM left in App Windows and attached with a long run.log hides its VM window once, for the Windows running now.
    func testAWaitingModeEntersOnceTheAttachBacklogIsRead() throws {
        let rig = try Rig(); defer { rig.clean() }
        let filler = String(repeating: "BVAGENT FILLER " + String(repeating: "x", count: 100) + "\n", count: 11_000) // > 1 MiB
        let boot = "BVAGENT READY host=test t=1\nBVAGENT SERVICE start t=2\n"
        try (boot + filler + HvfGuestResetRecord.processRecreation + "\n" + boot + filler).write(
            to: rig.root.appendingPathComponent("run.log"), atomically: true, encoding: .utf8)
        rig.session.markStopped()
        rig.session.appWindowsPending = rig.controller // as the open VM window's resumeRememberedAppWindows at Start
        XCTAssertTrue(rig.session.attachToRunningVM()) // run.log is read 1 MiB a poll
        for _ in 0..<3 { rig.session.poll() }
        XCTAssertEqual(rig.vmWindow.calls.map { $0.shown }, [false], "entered once, not for the old Windows")
        XCTAssertEqual(rig.lists.count, 1)
        rig.controller.leave()
    }
}
