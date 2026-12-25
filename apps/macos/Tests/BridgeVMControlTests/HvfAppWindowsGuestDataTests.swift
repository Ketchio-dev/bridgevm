import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import BridgeVMControl

/// App Windows against odd but possible guest data, and when the Mac screen changes while it is on.
@MainActor
final class HvfAppWindowsGuestDataTests: XCTestCase {
    private typealias Rig = HvfAppWindowsRig.Rig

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

    /// A minimized window's Dock tile: its app's icon, asked for until it comes. Only a picture of the right size is shown.
    func testAMinimizedWindowGetsItsAppsIcon() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        let rows = [("43", 0, 0, 640, 480, "Mail")]
        var asked: Int { rig.agent.filter { $0 == "WINICON 43" }.count }
        try rig.answer(rows)
        XCTAssertEqual(asked, 0)
        for _ in 1...2 {
            try rig.log("BVAGENT WINCHANGED\n"); try rig.answer(rows, tokens: ["43": "min=1"])
            try rig.log("BVAGENT WINCHANGED\n"); try rig.answer(rows)
        }
        XCTAssertEqual(asked, 1)
        let mail = try XCTUnwrap(rig.factory.window("43"))
        func packed(_ count: Int) throws -> String {
            var pixels = Data(count: count)
            pixels.replaceSubrange(0..<4, with: [0, 0, 255, 255]) // the top left one: opaque red, as BGRA
            return (try (pixels as NSData).compressed(using: .zlib) as Data).base64EncodedString()
        }
        let feed = rig.session.events.count, size = 128 * 128 * 4
        for bad in ["none", "", try packed(size - 4), try packed(size + 4), try packed(64 << 20)] {
            try rig.log("BVAGENT CMD WINICON 43 exit=1\n| \(bad)\nBVAGENT END WINICON 43\n")
            XCTAssertNil(mail.icon)
        }
        // Windows had none in time (its shell answers slowly at first): asked again with the next list.
        try rig.log("BVAGENT WINCHANGED\n"); try rig.answer(rows, tokens: ["43": "min=1"])
        XCTAssertEqual(asked, 2)
        try rig.log("BVAGENT CMD WINICON 43 exit=0\n| \(try packed(size))\nBVAGENT END WINICON 43\n")
        let icon = NSBitmapImageRep(cgImage: try XCTUnwrap(mail.icon))
        let corner = try XCTUnwrap(icon.colorAt(x: 0, y: 0)), rest = try XCTUnwrap(icon.colorAt(x: 5, y: 5))
        XCTAssertEqual([corner.redComponent, corner.blueComponent, corner.alphaComponent, rest.alphaComponent], [1, 0, 1, 0])
        XCTAssertEqual(rig.session.events.count, feed, "no picture in the activity feed")
    }

    func testAnIconThatNeverComesIsAskedForThreeTimes() throws {
        let rig = try Rig(); defer { rig.clean() }
        XCTAssertTrue(rig.controller.enter())
        defer { rig.controller.leave() }
        for _ in 1...5 {
            try rig.log("BVAGENT WINCHANGED\n")
            try rig.answer([("43", 0, 0, 640, 480, "Mail")], tokens: ["43": "min=1"])
            try rig.log("BVAGENT CMD WINICON 43 exit=1\n| none\nBVAGENT END WINICON 43\n")
        }
        XCTAssertEqual(rig.agent.filter { $0 == "WINICON 43" }.count, 3)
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

    /// The request alone doesn't mean Windows has resized. Check a fresh list in the new pixel
    /// coordinates and a Mac move after that list, not just the old windows during the switch.
    func testLiveRetinaChangeMapsFreshGuestWindowsAndMacMovesAtTheNewScale() throws {
        let rig = try Rig(); defer { rig.clean() }
        let fixture = try HvfRuntimeSessionStoreFixture(); defer { fixture.clean() }
        var saved = fixture.config("app-windows-retina")
        saved.virtioDisplayDriverInstalled = true
        rig.session.config.libraryContext = .init(config: saved, rootURL: fixture.root)
        rig.session.config.virtioGpu2d = true
        defer {
            rig.controller.leave()
            rig.session.attachedToExistingProcess = false
            rig.session.connectionState = .stopped
            _ = rig.session.applyRetinaResolutionToggle(false) // clear the pending test choice
        }
        XCTAssertTrue(rig.controller.enter())
        try rig.answer([("42", 100, 50, 400, 300, "Editor")])
        let editor = try XCTUnwrap(rig.factory.window("42"))
        let original = CGRect(x: 100, y: 525, width: 400, height: 300)
        XCTAssertEqual(editor.frame, original)
        XCTAssertTrue(rig.session.applyRetinaResolutionToggle(true) == (true, nil))
        XCTAssertEqual(rig.input.last, "RESIZE 2880x1750@200")
        XCTAssertEqual(rig.lists.count, 2)
        // The first reply can still describe the old desktop. A notification while it is
        // pending gets a fresh list; the later guest coordinates are the stable case.
        rig.controller.consume(["BVAGENT WINCHANGED"])
        try rig.answer([("42", 100, 50, 400, 300, "Editor")])
        XCTAssertEqual(rig.lists.count, 3)
        try rig.answer([("42", 200, 100, 800, 600, "Editor")])
        XCTAssertEqual(rig.controller.desktop.pixels, CGSize(width: 2880, height: 1750))
        XCTAssertEqual(editor.frame, original)
        XCTAssertEqual(rig.factory.made.count, 1, "Reposition the existing window")
        XCTAssertEqual(rig.input.count, 3, "Only one resize for the change")
        rig.controller.act(.moved(original.offsetBy(dx: 20, dy: -10)), on: "42")
        XCTAssertEqual(rig.agent.last, "WINBOUNDS 42 240 120 800 600")
        rig.controller.leave()
        XCTAssertEqual(rig.input.last, "RESIZE 2560x1600@200", "The VM window returns at the new scale")
        XCTAssertTrue(rig.controller.enter())
        XCTAssertEqual(rig.input.last, "RESIZE 2880x1750@200")
        try rig.answer([("42", 200, 100, 800, 600, "Editor")])
        let reopened = try XCTUnwrap(rig.factory.window("42"))
        XCTAssertEqual(reopened.frame, original)
        XCTAssertTrue(rig.session.applyRetinaResolutionToggle(false) == (false, nil))
        XCTAssertEqual(rig.input.last, "RESIZE 1440x875@100")
        try rig.answer([("42", 100, 50, 400, 300, "Editor")])
        XCTAssertEqual(reopened.frame, original)
        rig.controller.leave()
        XCTAssertEqual(rig.input.last, "RESIZE 1280x800@100")
        XCTAssertEqual(HvfHostSettingLiveSave.preview(saved).retinaResolution, false)
    }

    func testStandardAndOverLimitScreensKeepTheirLayoutButStillRequest100Percent() throws {
        for (width, scale) in [(1440, 1), (2560, 2)] {
            let rig = try Rig(); defer { rig.clean() }
            let desktop = HvfAppWindowsDesktop(visibleFrame: CGRect(x: 0, y: 0, width: width, height: 875),
                                               backingScale: CGFloat(scale), retina: nil)
            rig.controller.useDesktop(desktop)
            rig.session.config.virtioGpu2d = true
            XCTAssertTrue(rig.controller.enter())
            try rig.answer([("42", 100, 50, 400, 300, "Editor")])
            let editor = try XCTUnwrap(rig.factory.window("42"))
            rig.session.config.retinaResolution = true
            rig.session.displayResizeSettingChanged()
            XCTAssertEqual(rig.input.last, "RESIZE \(width)x875@100")
            let sent = rig.input
            rig.session.config.retinaResolution = false
            rig.session.displayResizeSettingChanged()
            XCTAssertEqual(rig.input, sent, "Same pixel size and scale")
            XCTAssertEqual(rig.controller.desktop, desktop)
            XCTAssertEqual(editor.updates, 0)
            XCTAssertEqual(rig.lists.count, 1)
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
