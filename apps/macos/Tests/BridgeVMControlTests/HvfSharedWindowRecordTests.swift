import Foundation
import XCTest
import BridgeVMWindowProtocol

final class HvfSharedWindowRecordTests: XCTestCase {
  func testProductTargetUsesValidatedWindowRecord() throws {
    let title = "\u{ba54}\u{baa8}\u{c7a5}"
    let encoded = Data(title.utf8).base64EncodedString()
    let record = try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 00042 7 -10 20 640 480 \(encoded)"))
    XCTAssertEqual(record.id, "42")
    XCTAssertEqual(record.processID, 7)
    XCTAssertEqual(record.x, -10)
    XCTAssertEqual(record.width, 640)
    XCTAssertEqual(record.title, title)
    XCTAssertFalse(record.isMinimized)
    XCTAssertFalse(record.isForeground)
    XCTAssertNil(record.exe)
    XCTAssertNil(record.owner)
    XCTAssertFalse(record.isPopup)
  }

  /// Found live: a window titled only U+FEFF ended App Windows (Foundation dropped the byte-order mark, the title came
  /// out empty and the list failed). Every invisible title is a title, and a leading U+FEFF stays.
  func testATitleOfInvisibleCharactersIsKept() throws {
    for title in ["\u{FEFF}", "\u{200B}", "\u{FEFF}Report.txt - Tool"] {
      let encoded = Data(title.utf8).base64EncodedString()
      let record = try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 42 7 0 0 640 480 \(encoded)"), "\(title.unicodeScalars.map(\.value))")
      XCTAssertEqual(Array(record.title.unicodeScalars), Array(title.unicodeScalars))
    }
  }

  /// A dialog names the app window it belongs to; a menu (titled with its class name) is a popup of it too.
  func testOwnedAndPopupTokens() throws {
    let dialog = try XCTUnwrap(GuestWindowRecord(
      protocolLine: "WIN 43 7 100 80 400 300 \(Data("Save As".utf8).base64EncodedString()) fg=1 own=00042"))
    XCTAssertEqual(dialog.owner, "42")
    XCTAssertFalse(dialog.isPopup)
    XCTAssertTrue(dialog.isForeground)
    let menu = try XCTUnwrap(GuestWindowRecord(
      protocolLine: "WIN 44 7 10 30 200 120 \(Data("#32768".utf8).base64EncodedString()) own=42 pop=1"))
    XCTAssertEqual(menu.owner, "42")
    XCTAssertTrue(menu.isPopup)
    let odd = try XCTUnwrap(GuestWindowRecord(
      protocolLine: "WIN 44 7 10 30 200 120 \(Data("#32768".utf8).base64EncodedString()) own=0 pop=0"))
    XCTAssertNil(odd.owner, "no window has handle 0")
    XCTAssertFalse(odd.isPopup)
  }

  /// The taskbar, listed while Windows shows it: a popup of no app window marked bar=1.
  func testTaskbarToken() throws {
    let title = Data("Taskbar".utf8).base64EncodedString()
    XCTAssertTrue(try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 65730 7 0 752 1280 48 \(title) pop=1 bar=1")).isTaskbar)
    XCTAssertFalse(try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 65730 7 0 752 1280 48 \(title) pop=1")).isTaskbar)
  }

  /// An app window Windows lets the user resize, in its restored state; an older agent sends no token.
  func testResizeToken() throws {
    let title = Data("Notepad".utf8).base64EncodedString()
    XCTAssertTrue(try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 42 7 0 0 640 480 \(title) resize=1")).isResizable)
    XCTAssertFalse(try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 42 7 0 0 640 480 \(title)")).isResizable)
  }

  /// The window rect around the visible frame (Windows' invisible resize border); one that does not contain the
  /// frame or does not read is none.
  func testOuterToken() throws {
    let title = Data("Notepad".utf8).base64EncodedString()
    let record = try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 42 7 100 20 640 480 \(title) fg=1 outer=93,20,654,487"))
    XCTAssertEqual(record.outer, CGRect(x: 93, y: 20, width: 654, height: 487))
    XCTAssertEqual(record.x, 100)
    XCTAssertTrue(record.isForeground)
    XCTAssertNil(try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 42 7 100 20 640 480 \(title)")).outer)
    for bad in ["101,20,654,487", "93,20,654", "93,20,654,487,1", "93,20,0,487", "93,x,654,487", ""] {
      let odd = try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 42 7 100 20 640 480 \(title) outer=\(bad)"), bad)
      XCTAssertNil(odd.outer, bad)
    }
  }

  func testOptionalTrailingTokensAreReadAndUnknownOnesIgnored() throws {
    let title = Data("Untitled - Notepad".utf8).base64EncodedString()
    let exe = Data("notepad.exe".utf8).base64EncodedString()
    let record = try XCTUnwrap(GuestWindowRecord(
      protocolLine: "WIN 42 7 -10 20 640 480 \(title) min=1 fg=1 exe=\(exe) later=x bare"))
    XCTAssertEqual(record.id, "42")
    XCTAssertEqual(record.title, "Untitled - Notepad")
    XCTAssertEqual(record.height, 480)
    XCTAssertTrue(record.isMinimized)
    XCTAssertTrue(record.isForeground)
    XCTAssertEqual(record.exe, "notepad.exe")
    // A token it cannot read leaves that field unset, not the row.
    let odd = try XCTUnwrap(GuestWindowRecord(protocolLine: "WIN 42 7 0 0 10 10 \(title) exe=!!! fg=0"))
    XCTAssertNil(odd.exe)
    XCTAssertFalse(odd.isForeground)
  }

  func testProductTargetRejectsMalformedIdentityAndGeometry() {
    for line in [
      "WIN bad 7 0 0 10 10 QQ==", "WIN 1 0 0 0 10 10 QQ==",
      "WIN 1 7 0 0 0 10 QQ==", "WIN 1 7 2147483648 0 10 10 QQ==",
      "WIN 1 7 40000 0 10 10 QQ==", "WIN 1 7 0 0 2147483647 2147483647 QQ==",
      "WIN 1 7 0 0 10 10 /w==", "WIN 1 7 0 0 10 10 ???",
      "WIN 1 7 0 0 10 10"
    ] {
      XCTAssertNil(GuestWindowRecord(protocolLine: line))
    }
  }
}
