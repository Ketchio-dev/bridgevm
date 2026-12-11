import CoreGraphics
import Foundation
import XCTest
import BridgeVMWindowProtocol
@testable import BridgeVMControl

final class HvfAppWindowsModelTests: XCTestCase {
    private func window(_ id: String, _ x: Int, _ y: Int, _ title: String, minimized: Bool = false) -> HvfAppWindow {
        HvfAppWindow(id: id, guestFrame: CGRect(x: x, y: y, width: 400, height: 300), title: title, minimized: minimized)
    }

    /// Gone windows close first; new, moved, renamed and minimized ones follow back to front, so the front one ends on top.
    func testChangesFollowTheNewList() {
        let mail = window("1", 0, 0, "Mail"), word = window("2", 50, 50, "Word"), paint = window("3", 90, 90, "Paint")
        let movedMail = window("1", 10, 20, "Mail"), renamedWord = window("2", 50, 50, "Word - Doc1")
        let calc = window("4", 5, 5, "Calculator")
        XCTAssertEqual(HvfAppWindows.changes(from: [mail, word, paint], to: [calc, movedMail, renamedWord]),
                       [.close(id: "3"), .update(renamedWord), .update(movedMail), .open(calc)])
        let minimizedMail = window("1", 10, 20, "Mail", minimized: true)
        XCTAssertEqual(HvfAppWindows.changes(from: [calc, movedMail, renamedWord], to: [calc, minimizedMail, renamedWord]),
                       [.update(minimizedMail)])
        XCTAssertEqual(HvfAppWindows.changes(from: [calc, minimizedMail], to: [calc, minimizedMail]), [], "nothing changed")
        XCTAssertEqual(HvfAppWindows.changes(from: [], to: [calc, mail]), [.open(mail), .open(calc)])
    }

    /// AppKit moves a child window with its parent, Windows does not: an owned window is put back when its owner
    /// moves. Owners open first, and a window that becomes owned is made again as a child.
    func testOwnedWindowsFollowTheirOwners() {
        let notepad = window("1", 0, 0, "Notepad"), movedNotepad = window("1", 40, 0, "Notepad")
        let find = HvfAppWindow(id: "2", guestFrame: CGRect(x: 500, y: 100, width: 300, height: 150), title: "Find",
                                owner: "1")
        XCTAssertEqual(HvfAppWindows.changes(from: [find, notepad], to: [find, movedNotepad]),
                       [.update(movedNotepad), .update(find)])
        XCTAssertEqual(HvfAppWindows.changes(from: [], to: [notepad, find]), [.open(notepad), .open(find)])
        let unowned = HvfAppWindow(id: "2", guestFrame: find.guestFrame, title: "Find")
        XCTAssertEqual(HvfAppWindows.changes(from: [unowned, notepad], to: [find, notepad]), [.close(id: "2"), .open(find)])
    }

    /// Until records carry `min=1`, Windows' parking spot for a minimized window says it.
    func testRecordMapsToAppWindow() throws {
        let title = Data("Notepad".utf8).base64EncodedString()
        let shown = HvfAppWindow(try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 42 7 10 -8 640 480 \(title)")))
        XCTAssertEqual(shown, HvfAppWindow(id: "42", guestFrame: CGRect(x: 10, y: -8, width: 640, height: 480), title: "Notepad"))
        let parked = HvfAppWindow(try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 43 7 -32000 -32000 160 28 \(title)")))
        XCTAssertTrue(parked.minimized)
        XCTAssertEqual(shown.outerFrame, shown.guestFrame, "no outer=: the window rect is the visible frame")
        let bordered = HvfAppWindow(try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 42 7 10 -8 640 480 \(title) outer=3,-8,654,487")))
        XCTAssertEqual(bordered.guestFrame, shown.guestFrame)
        XCTAssertEqual(bordered.outerFrame, CGRect(x: 3, y: -8, width: 654, height: 487))
    }

    /// The crop is the window rect, Windows' invisible resize border included, cut to the guest desktop but never less
    /// than the visible frame.
    func testCropTakesInTheResizeBorderOnTheDesktop() {
        let desktop = HvfAppWindowsDesktop(visibleFrame: CGRect(x: 0, y: 70, width: 1440, height: 805), backingScale: 2,
                                           retina: nil)
        let notepad = HvfAppWindow(id: "42", guestFrame: CGRect(x: 100, y: 0, width: 640, height: 480), title: "Notepad",
                                   outerFrame: CGRect(x: 93, y: 0, width: 654, height: 487))
        XCTAssertEqual(desktop.crop(for: notepad), notepad.outerFrame)
        let maximized = HvfAppWindow(id: "43", guestFrame: CGRect(x: 0, y: 0, width: 1440, height: 805), title: "Word",
                                     outerFrame: CGRect(x: -8, y: -8, width: 1456, height: 821))
        XCTAssertEqual(desktop.crop(for: maximized), maximized.guestFrame)
        let plain = HvfAppWindow(id: "44", guestFrame: CGRect(x: -50, y: 10, width: 300, height: 200), title: "Paint")
        XCTAssertEqual(desktop.crop(for: plain), plain.guestFrame, "no border: the visible frame, off the desktop or not")
    }

    /// 1440x900 screen, 25 pt menu bar, 70 pt Dock: the guest desktop is the 1440x805 between them at 1x.
    func testMacFrameAtScale1BelowTheMenuBar() {
        let desktop = HvfAppWindowsDesktop(visibleFrame: CGRect(x: 0, y: 70, width: 1440, height: 805), backingScale: 2,
                                           retina: nil)
        XCTAssertEqual(desktop.pixels, CGSize(width: 1440, height: 805))
        XCTAssertEqual(desktop.macFrame(for: CGRect(x: 0, y: 0, width: 1440, height: 805)), desktop.visibleFrame)
        XCTAssertEqual(desktop.macFrame(for: CGRect(x: 10, y: 20, width: 300, height: 200)),
                       CGRect(x: 10, y: 655, width: 300, height: 200), "top 20 px down from y=875, the menu bar's edge")
        let pointsOnly = HvfAppWindowsDesktop(visibleFrame: desktop.visibleFrame, backingScale: 2, retina: false)
        XCTAssertEqual(pointsOnly.pixels, desktop.pixels, "Retina off asks for points at 100 %")
    }

    /// A second screen left of the main one, Retina resolution on: guest pixels are half points.
    func testMacFrameAtScale2OnAnotherScreen() {
        let desktop = HvfAppWindowsDesktop(visibleFrame: CGRect(x: -1512, y: 0, width: 1512, height: 949), backingScale: 2,
                                           retina: true)
        XCTAssertEqual(desktop.pixels, CGSize(width: 3024, height: 1898))
        XCTAssertEqual(desktop.macFrame(for: CGRect(x: 100, y: 50, width: 800, height: 600)),
                       CGRect(x: -1462, y: 624, width: 400, height: 300))
    }

    func testVerbsForMacWindowActions() {
        let shown = window("42", 0, 0, "Mail"), minimized = window("42", 0, 0, "Mail", minimized: true)
        XCTAssertEqual(HvfAppWindows.verb(for: .becameKey, on: shown), "WINFOCUS 42")
        XCTAssertNil(HvfAppWindows.verb(for: .becameKey, on: minimized), "its restore brings it forward")
        XCTAssertEqual(HvfAppWindows.verb(for: .close, on: shown), "WINCLOSE 42")
        XCTAssertEqual(HvfAppWindows.verb(for: .miniaturize, on: shown), "WINMIN 42")
        XCTAssertNil(HvfAppWindows.verb(for: .miniaturize, on: minimized), "the Mac window follows the guest")
        XCTAssertEqual(HvfAppWindows.verb(for: .deminiaturize, on: minimized), "WINRESTORE 42")
        XCTAssertNil(HvfAppWindows.verb(for: .deminiaturize, on: shown))
    }

    /// `move=<hwnd>,<x>,<y>,<w>,<h>` tokens; none, or one that does not read, means list again.
    func testMovesInChangedNotice() {
        let moves = GuestWindowWire.moves(in: "BVAGENT WINCHANGED at=1 move=42,-8,20,300,200 later=x move=43,0,0,10,10\r")
        XCTAssertEqual(moves.map { $0.id }, ["42", "43"])
        XCTAssertEqual(moves.map { $0.frame }, [CGRect(x: -8, y: 20, width: 300, height: 200), CGRect(x: 0, y: 0, width: 10, height: 10)])
        XCTAssertEqual(moves.map { $0.outer }, moves.map { $0.frame }, "no outer=: the frame")
        let resized = GuestWindowWire.moves(
            in: "BVAGENT WINCHANGED at=1 move=42,10,20,300,200 outer=42,3,20,314,207 move=43,0,0,10,10 outer=43,1,1,5,5 outer=44,0,0,9,9")
        XCTAssertEqual(resized.map { $0.outer }, [CGRect(x: 3, y: 20, width: 314, height: 207), CGRect(x: 0, y: 0, width: 10, height: 10)],
                       "a window rect that does not contain the frame is not one")
        XCTAssertTrue(GuestWindowWire.moves(in: "BVAGENT WINCHANGED at=1").isEmpty)
        for bad in ["move=42,1,2,3", "move=42,1,2,0,4", "move=x,1,2,3,4", "move=42,1,2,3,4,5", "move=0,1,2,3,4"] {
            XCTAssertTrue(GuestWindowWire.moves(in: "BVAGENT WINCHANGED at=1 move=43,0,0,10,10 " + bad).isEmpty, bad)
        }
    }

    func testChangedNoticeMatcher() {
        XCTAssertTrue(GuestWindowWire.isChangedNotice("BVAGENT WINCHANGED"))
        XCTAssertTrue(GuestWindowWire.isChangedNotice("BVAGENT WINCHANGED\r"))
        XCTAssertTrue(GuestWindowWire.isChangedNotice("BVAGENT WINCHANGED t=5"))
        XCTAssertFalse(GuestWindowWire.isChangedNotice("BVAGENT WINCHANGEDX"))
        XCTAssertFalse(GuestWindowWire.isChangedNotice("WINCHANGED"), "guest serial text")
    }

    func testMenuTitle() {
        XCTAssertEqual(HvfAppWindows.menuTitle(on: false), "Enter App Windows")
        XCTAssertEqual(HvfAppWindows.menuTitle(on: true), "Leave App Windows")
    }

    /// Found by review: at a scale that is not whole (a 5120x1440 display fits the guest desktop to 3840x1061, 4/3 points
    /// a pixel) a move the Mac made grew the window a pixel each time, as AppKit's whole points were rounded outwards.
    /// A move keeps the size; a real resize changes it.
    func testAMacMoveAtAScaleThatIsNotWholeKeepsTheSize() throws {
        let desktop = HvfAppWindowsDesktop(visibleFrame: CGRect(x: 0, y: 25, width: 5120, height: 1415), backingScale: 1,
                                           retina: nil)
        XCTAssertEqual(desktop.pixels, CGSize(width: 3840, height: 1061))
        let window = HvfAppWindow(id: "42", guestFrame: CGRect(x: 100, y: 300, width: 640, height: 480), title: "Notepad")
        var mac = desktop.macFrame(for: desktop.crop(for: window)).integral // AppKit's whole points
        for step in 1...4 {
            mac = mac.offsetBy(dx: 100, dy: -50)
            let moved = desktop.guestFrame(for: window, macFrame: mac)
            XCTAssertEqual(moved.size, CGSize(width: 640, height: 480), "step \(step)")
            XCTAssertEqual(moved.minX, (100 + 75 * CGFloat(step)).rounded(), accuracy: 1, "step \(step)")
        }
        let wider = desktop.guestFrame(for: window, macFrame: mac.insetBy(dx: -40, dy: 0))
        XCTAssertEqual(wider.width, 640 + 60, accuracy: 1, "80 points wider is 60 pixels, give or take AppKit's rounding")
    }

}
