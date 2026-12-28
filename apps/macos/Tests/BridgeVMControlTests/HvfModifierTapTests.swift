import AppKit
import XCTest
@testable import BridgeVMControl

final class HvfModifierTapTests: XCTestCase {
    private let command: UInt16 = 0x37, rightCommand: UInt16 = 0x36, option: UInt16 = 0x3a, shift: UInt16 = 0x38

    func testBareCommandIsTheWindowsKeyAndBareOptionIsAlt() {
        var tap = HvfModifierTap()
        XCTAssertNil(tap.changed(keyCode: command, flags: .command))
        XCTAssertEqual(tap.changed(keyCode: command, flags: []), "win")
        XCTAssertNil(tap.changed(keyCode: command, flags: [.command, .capsLock]), "Caps Lock is not a modifier here")
        XCTAssertEqual(tap.changed(keyCode: command, flags: .capsLock), "win")
        XCTAssertNil(tap.changed(keyCode: option, flags: .option))
        XCTAssertEqual(tap.changed(keyCode: option, flags: []), "alt")
        XCTAssertNil(tap.changed(keyCode: command, flags: []), "a release without its press is no tap")
    }

    func testRightCommandNeverTapsSoAKoreanLanguageKeyDoesNotOpenStart() {
        var tap = HvfModifierTap()
        XCTAssertNil(tap.changed(keyCode: rightCommand, flags: .command))
        XCTAssertNil(tap.changed(keyCode: rightCommand, flags: []), "한/영 on right Command is no Windows key")
        XCTAssertNil(tap.changed(keyCode: rightCommand, flags: .command))
        XCTAssertNil(tap.changed(keyCode: command, flags: []), "nor does it arm the left key")
        XCTAssertNil(tap.changed(keyCode: command, flags: .command))
        XCTAssertEqual(tap.changed(keyCode: command, flags: []), "win")
    }

    func testAnotherModifierOrACancelEndsThePendingTap() {
        var tap = HvfModifierTap()
        XCTAssertNil(tap.changed(keyCode: command, flags: .command))
        XCTAssertNil(tap.changed(keyCode: shift, flags: [.command, .shift]))
        XCTAssertNil(tap.changed(keyCode: shift, flags: .command))
        XCTAssertNil(tap.changed(keyCode: command, flags: []), "Command+Shift released without a key")

        XCTAssertNil(tap.changed(keyCode: shift, flags: .shift))
        XCTAssertNil(tap.changed(keyCode: command, flags: [.shift, .command]), "pressed while another modifier was down")
        XCTAssertNil(tap.changed(keyCode: command, flags: .shift))

        // A key, click, scroll or focus loss (Command+Tab, window resign) cancels it.
        XCTAssertNil(tap.changed(keyCode: command, flags: .command))
        tap.cancel()
        XCTAssertNil(tap.changed(keyCode: command, flags: []))
        XCTAssertNil(tap.changed(keyCode: option, flags: .option))
        tap.cancel()
        XCTAssertNil(tap.changed(keyCode: option, flags: []))
    }

    func testOverlappingOptionKeysDoNotTapAlt() {
        var tap = HvfModifierTap()
        let rightOption: UInt16 = 0x3d
        XCTAssertNil(tap.changed(keyCode: option, flags: .option, keyPresses: 1))
        XCTAssertNil(tap.changed(keyCode: rightOption, flags: .option, keyPresses: 1))
        XCTAssertNil(tap.changed(keyCode: option, flags: .option, keyPresses: 1), "only right Option remains down")
        XCTAssertNil(tap.changed(keyCode: rightOption, flags: [], keyPresses: 1))
        XCTAssertNil(tap.changed(keyCode: rightOption, flags: .option, keyPresses: 1))
        XCTAssertEqual(tap.changed(keyCode: rightOption, flags: [], keyPresses: 1), "alt")
    }

    func testOptionPressedDuringCommandIsNeitherTap() {
        var tap = HvfModifierTap()
        XCTAssertNil(tap.changed(keyCode: command, flags: .command))
        XCTAssertNil(tap.changed(keyCode: option, flags: [.command, .option]))
        XCTAssertNil(tap.changed(keyCode: option, flags: .command))
        XCTAssertNil(tap.changed(keyCode: command, flags: []))
    }

    /// macOS keeps the keys of its own shortcuts and of other apps' hotkeys (⌘F3, ⌘Tab left with Esc): the view sees
    /// only Command go down and up, and that opened Start in Windows.
    func testAShortcutTheMacTookIsNoTap() {
        var tap = HvfModifierTap()
        XCTAssertNil(tap.changed(keyCode: command, flags: .command, keyPresses: 6))
        XCTAssertNil(tap.changed(keyCode: command, flags: [], keyPresses: 7))
        XCTAssertNil(tap.changed(keyCode: command, flags: .command, keyPresses: 7))
        XCTAssertNil(tap.changed(keyCode: command, flags: .command, keyPresses: 8), "a repeated down is not a fresh press")
        XCTAssertNil(tap.changed(keyCode: command, flags: [], keyPresses: 8))
        XCTAssertNil(tap.changed(keyCode: command, flags: .command, keyPresses: 8))
        XCTAssertEqual(tap.changed(keyCode: command, flags: [], keyPresses: 8), "win")
    }
}
