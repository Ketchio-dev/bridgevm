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
      "WIN 1 7 0 0 10 10 /w==", "WIN 1 7 0 0 10 10 ???",
      "WIN 1 7 0 0 10 10"
    ] {
      XCTAssertNil(GuestWindowRecord(protocolLine: line))
    }
  }
}
