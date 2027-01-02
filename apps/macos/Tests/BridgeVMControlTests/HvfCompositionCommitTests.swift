#if canImport(AppKit)
import AppKit
import Carbon.HIToolbox
import XCTest
@testable import BridgeVMControl

/// A chord, a bare modifier tap or a click first commits the syllable being composed, as a Mac does:
/// 감사합니다 then ⌘S saves 감사합니다, not 감사합니. Focus loss commits it too; a target change discards it.
@MainActor
final class HvfCompositionCommitTests: XCTestCase {
    /// agent.ctl lines up to the end of negotiation; `deliver` acknowledges everything after them.
    private var negotiated = 0

    func testModifierTapCannotBeginWhileWindowsIsPausedOrSuspending() throws {
        let store = try HvfRuntimeSessionStoreFixture(); defer { store.clean() }
        for suspend in [false, true] {
            try withOrderedDisplay { view, session, fixture in
                session.config.libraryContext = .init(config: store.config(), rootURL: store.root)
                if suspend {
                    XCTAssertEqual(session.requestSuspend(), .requested)
                } else {
                    XCTAssertEqual(session.requestPause(), .requested)
                    session.pauseReported("BVPAUSE paused")
                }
                view.flagsChanged(with: try modifier(0x37, flags: .command))
                if suspend {
                    session.suspendReported("BVSUSPEND failed: busy")
                } else {
                    XCTAssertEqual(session.requestResume(), .requested)
                    session.pauseReported("BVPAUSE resumed")
                }
                view.flagsChanged(with: try modifier(0x37, flags: []))
                XCTAssertEqual(try deliver(fixture, session), [], "a press during the pause cannot open Start")
                view.flagsChanged(with: try modifier(0x37, flags: .command))
                view.flagsChanged(with: try modifier(0x37, flags: []))
                XCTAssertEqual(try deliver(fixture, session), ["KEYINPUT win"])
            }
        }
    }

    func testCompositionStartedWhilePausedDoesNotReachWindowsAfterResume() throws {
        try withOrderedDisplay { view, session, fixture in
            XCTAssertEqual(session.requestPause(), .requested)
            session.pauseReported("BVPAUSE paused")
            let none = NSRange(location: NSNotFound, length: 0)
            view.setMarkedText("한", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
            XCTAssertFalse(view.hasMarkedText())
            XCTAssertEqual(session.requestResume(), .requested)
            session.pauseReported("BVPAUSE resumed")
            view.commitTextCompositionForFocusLoss()
            type(view, committed: nil, composing: "글")
            view.commitTextCompositionForFocusLoss()
            XCTAssertEqual(try deliver(fixture, session), ["TEXTINPUT 글"])
        }
    }

    func testHeldChordInFlightAtPauseGetsOneReleaseAcrossResume() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture(); defer { fixture.remove() }
        try withDisplay(fixture) { view, session in
            try fixture.negotiateOrderedInput(session, modifierChords: true, keys: ["HOLD"])
            negotiated = try fixture.commands().count
            view.keyDown(with: try key("\u{13}", ignoring: "s", code: 0x01, flags: .control))
            XCTAssertEqual(try fixture.commands().count, negotiated + 1)
            XCTAssertEqual(session.requestPause(), .requested)
            session.pauseReported("BVPAUSE paused")
            XCTAssertEqual(session.requestResume(), .requested)
            session.pauseReported("BVPAUSE resumed")
            view.flagsChanged(with: try modifier(0x3b, flags: []))
            view.keyUp(with: try key("s", code: 0x01, flags: [], type: .keyUp))
            XCTAssertEqual(try deliver(fixture, session), ["KEYINPUT down:ctrl+s", "KEYINPUT up:ctrl+s"])
            XCTAssertTrue(session.heldKeys.actions.isEmpty)
        }
    }

    func testCommandReleasedAfterWindowsRestartsDoesNotOpenStart() throws {
        try withOrderedDisplay { view, session, fixture in
            view.flagsChanged(with: try modifier(0x37, flags: .command))
            try fixture.appendLog(HvfGuestResetRecord.processRecreation + "\n")
            session.poll()
            XCTAssertTrue(view.guestModifierChords)
            view.flagsChanged(with: try modifier(0x37, flags: []))
            XCTAssertNil(try fixture.bytes(fixture.input), "the old press belongs to the previous boot")
            view.flagsChanged(with: try modifier(0x37, flags: .command))
            view.flagsChanged(with: try modifier(0x37, flags: []))
            XCTAssertEqual(try fixture.bytes(fixture.input), Data("KEY win\n".utf8))
        }
    }

    func testCommandChordSendsTheComposedSyllableBeforeTheChord() throws {
        try withOrderedDisplay { view, session, fixture in
            type(view, committed: "감사합니", composing: "다")
            XCTAssertTrue(view.performKeyEquivalent(with: try key("s", code: 0x01, flags: .command)))
            XCTAssertFalse(view.hasMarkedText())
            XCTAssertEqual(try deliver(fixture, session), ["TEXTINPUT 감사합니", "TEXTINPUT 다", "KEYINPUT ctrl+s"])
        }
    }

    func testControlAndOptionChordsAndABareCommandTapCommitFirst() throws {
        try withOrderedDisplay { view, session, fixture in
            type(view, committed: nil, composing: "한")
            view.keyDown(with: try key("\u{1}", ignoring: "a", code: 0x00, flags: .control))
            type(view, committed: nil, composing: "글")
            view.keyDown(with: try key("\u{f702}", code: 0x7b, flags: [.option, .numericPad, .function]))
            type(view, committed: nil, composing: "다")
            view.flagsChanged(with: try modifier(0x37, flags: .command))
            view.flagsChanged(with: try modifier(0x37, flags: []))
            XCTAssertFalse(view.hasMarkedText())
            XCTAssertEqual(try deliver(fixture, session), ["TEXTINPUT 한", "KEYINPUT ctrl+a", "TEXTINPUT 글",
                                                           "KEYINPUT ctrl+left", "TEXTINPUT 다", "KEYINPUT win"])
        }
    }

    /// ⌘Space set to switch the Mac's input source (한/영): macOS takes the Space, so the view sees Command
    /// go down and up with no key between. The input source change ends that tap: Start stays shut.
    func testSwitchingTheMacInputSourceWithCommandSpaceSendsNoWindowsKey() throws {
        try withOrderedDisplay { view, session, fixture in
            view.flagsChanged(with: try modifier(0x37, flags: .command))
            NotificationCenter.default.post(name: NSTextInputContext.keyboardSelectionDidChangeNotification,
                                            object: view.inputContext)
            view.flagsChanged(with: try modifier(0x37, flags: []))
            view.flagsChanged(with: try modifier(0x37, flags: .command))
            view.flagsChanged(with: try modifier(0x37, flags: []))
            XCTAssertEqual(try deliver(fixture, session), ["KEYINPUT win"], "only the later, plain tap")
        }
    }

    /// Right Option is AltGr: ⌥E is € on a German Mac keyboard and Windows (en-US) has no key for it, so the
    /// character is typed; with Shift too. Left Option stays Alt, and right Option still is on Space and arrows.
    func testRightOptionTypesTheCharacterAndLeftOptionStaysAlt() throws {
        let right = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x40)
        let left = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)
        try withOrderedDisplay { view, session, fixture in
            view.keyDown(with: try key("€", ignoring: "e", code: 0x0e, flags: right))
            view.keyDown(with: try key("’", ignoring: "E", code: 0x0e, flags: right.union(.shift)))
            view.keyDown(with: try key("€", ignoring: "e", code: 0x0e, flags: left))
            view.keyDown(with: try key("€", ignoring: "e", code: 0x0e, flags: left.union(right)))
            view.keyDown(with: try key("\u{a0}", ignoring: " ", code: 0x31, flags: right))
            view.keyDown(with: try key("\u{f702}", code: 0x7b, flags: right.union([.numericPad, .function])))
            XCTAssertEqual(try deliver(fixture, session), ["TEXTINPUT €", "TEXTINPUT ’", "KEYINPUT alt+e", "KEYINPUT alt+e",
                                                           "KEYINPUT alt+space", "KEYINPUT ctrl+left"])
        }
    }

    /// ⌥L is @ on a German Mac keyboard, ⌥5 is [: Windows (en-US) has no other key for them, so they
    /// are typed, not sent as Alt+L. A US ⌥S (ß) is still Alt+S.
    func testAnOptionCharacterInASCIIIsTypedAndAUSOptionLetterIsAlt() throws {
        try withOrderedDisplay { view, session, fixture in
            view.keyDown(with: try key("@", ignoring: "l", code: 0x25, flags: .option))
            view.keyDown(with: try key("[", ignoring: "5", code: 0x17, flags: .option))
            view.keyDown(with: try key("ß", ignoring: "s", code: 0x01, flags: .option))
            view.keyDown(with: try key("\u{f702}", code: 0x7b, flags: [.option, .numericPad, .function]))
            XCTAssertEqual(try deliver(fixture, session), ["TEXTINPUT @", "TEXTINPUT [", "KEYINPUT alt+s", "KEYINPUT ctrl+left"])
        }
    }

    /// Left ⌥N on a German, Swiss German or French Mac keyboard is a dead key that types ~ with Space: macOS gives the
    /// key-down no characters, so it must reach the input method, not go to Windows as Alt+N.
    func testALeftOptionDeadKeyTypingASCIIIsNotSentAsAlt() throws {
        let layout = HvfHostKeyCommand.deadKeyResult
        defer { HvfHostKeyCommand.deadKeyResult = layout }
        HvfHostKeyCommand.deadKeyResult = { keyCode, flags in
            keyCode == 0x2d && flags.contains(.option) ? "~" : nil
        }
        try withOrderedDisplay { view, session, fixture in
            view.keyDown(with: try key("", ignoring: "n", code: 0x2d, flags: leftOption))
            let sent = try deliver(fixture, session)
            XCTAssertFalse(sent.contains("KEYINPUT alt+n"), "\(sent)")
        }
    }

    /// A US ⌥N is a dead key too, but its accent (˜) is not ASCII: Alt+N stays the chord, as with no dead key.
    func testALeftOptionDeadKeyWithANonASCIIAccentStaysAlt() throws {
        let layout = HvfHostKeyCommand.deadKeyResult
        defer { HvfHostKeyCommand.deadKeyResult = layout }
        HvfHostKeyCommand.deadKeyResult = { keyCode, _ in keyCode == 0x2d ? "\u{2dc}" : nil }
        try withOrderedDisplay { view, session, fixture in
            view.keyDown(with: try key("", ignoring: "n", code: 0x2d, flags: leftOption))
            view.keyDown(with: try key("", ignoring: "j", code: 0x26, flags: leftOption))
            XCTAssertEqual(try deliver(fixture, session), ["KEYINPUT alt+n", "KEYINPUT alt+j"])
        }
    }

    /// The Mac's own layouts: ⌥N then Space is ~ on German, Swiss German and French keyboards, ˜ on a US one.
    func testTheMacLayoutsGiveTheOptionNDeadKeysAccent() throws {
        for (id, accent) in [("com.apple.keylayout.German", "~"), ("com.apple.keylayout.SwissGerman", "~"),
                             ("com.apple.keylayout.French", "~"), ("com.apple.keylayout.US", "\u{2dc}")] {
            let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
            let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]
            let source = try XCTUnwrap(sources?.first, id)
            XCTAssertEqual(HvfHostKeyCommand.deadKeyResult(0x2d, leftOption, layout: source), accent, id)
            XCTAssertNil(HvfHostKeyCommand.deadKeyResult(0x2d, [], layout: source), "plain N is no dead key on \(id)")
        }
    }

    /// ⌘ pressed during a drag (⌘ is Ctrl on clicks, so a Ctrl+drop copies in Explorer) and let go after the
    /// drop is no bare ⌘ tap: Windows must not also get the Windows key and open Start.
    func testCommandPressedDuringADragSendsNoWindowsKey() throws {
        try withOrderedDisplay { view, session, fixture in
            view.mouseDown(with: try click())
            view.flagsChanged(with: try modifier(0x37, flags: .command))
            view.mouseDragged(with: try mouse(.leftMouseDragged, flags: .command, pressure: 1))
            view.mouseUp(with: try mouse(.leftMouseUp, flags: .command, pressure: 0))
            view.flagsChanged(with: try modifier(0x37, flags: []))
            let sent = try deliver(fixture, session)
            XCTAssertFalse(sent.contains("KEYINPUT win"), "\(sent)")
        }
    }

    func testClickOnTheOrderedRouteSendsTheSyllableBeforeThePress() throws {
        try withOrderedDisplay { view, session, fixture in
            type(view, committed: nil, composing: "다")
            view.mouseDown(with: try click())
            XCTAssertFalse(view.hasMarkedText())
            let sent = try deliver(fixture, session)
            XCTAssertEqual(sent.first, "TEXTINPUT 다")
            XCTAssertEqual(sent.dropFirst().first?.hasPrefix("POINTERINPUT press:"), true, "\(sent)")
        }
    }

    /// The older resident agent's route: Hangul is a clipboard paste. A chord waits behind it, but a
    /// press cancels a pending paste, so a click still discards the syllable.
    func testClipboardRoutePastesTheSyllableBeforeTheChordAndAClickDiscardsIt() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try withDisplay(fixture) { view, session in
            try fixture.connect(session)
            type(view, committed: nil, composing: "다")
            XCTAssertTrue(view.performKeyEquivalent(with: try key("s", code: 0x01, flags: .command)))
            let paste = try XCTUnwrap(try fixture.commands().last)
            XCTAssertTrue(paste.contains(Data("다".utf8).base64EncodedString()), paste)
            XCTAssertNil(try fixture.bytes(fixture.input), "Ctrl+S waits behind the paste")
            try acknowledgePaste(paste, fixture)
            session.poll()
            XCTAssertEqual(try fixture.bytes(fixture.input), Data("KEY ctrl+v\nKEY ctrl+s\n".utf8))

            type(view, committed: nil, composing: "한")
            view.mouseDown(with: try click())
            XCTAssertFalse(view.hasMarkedText())
            XCTAssertEqual(try fixture.commands(), [paste], "no paste the press would cancel")
            let input = String(decoding: try XCTUnwrap(try fixture.bytes(fixture.input)), as: UTF8.self)
            XCTAssertTrue(input.hasPrefix("KEY ctrl+v\nKEY ctrl+s\nPOINTER press:"), input)
        }
    }

    /// Ctrl+Z (or left ⌥Z, Alt+Z) held on the HID route, then Control released with Z still down: as on a PC the
    /// chord goes up with its modifier, before the Mac's repeat of plain z is typed. Z's key-up then sends nothing.
    func testReleasingAModifierReleasesTheHeldChordThatUsedIt() throws {
        let leftOption = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try withDisplay(fixture) { view, session in
            try fixture.connect(session)
            for (chord, modifierCode, flags) in [("\u{1a}", UInt16(0x3b), NSEvent.ModifierFlags.control),
                                                 ("Ω", UInt16(0x3a), leftOption)] {
                view.keyDown(with: try key(chord, ignoring: "z", code: 0x06, flags: flags))
                view.flagsChanged(with: try modifier(modifierCode, flags: []))
                view.keyDown(with: try key("z", code: 0x06, flags: [], isARepeat: true))
                view.keyUp(with: try key("z", code: 0x06, flags: [], type: .keyUp))
            }
            let input = String(decoding: try XCTUnwrap(try fixture.bytes(fixture.input)), as: UTF8.self)
            XCTAssertEqual(input.split(separator: "\n").map(String.init),
                           ["KEY down:ctrl+z", "KEY up:ctrl+z", "KEY text-hex:7a",
                            "KEY down:alt+z", "KEY up:alt+z", "KEY text-hex:7a"])
        }
    }

    /// ⌘Tab to another app, or a click in the VM window's toolbar, while 다 is still being composed.
    func testFocusLossSendsTheComposedSyllableOnce() throws {
        try withOrderedDisplay { view, session, fixture in
            type(view, committed: "감사합니", composing: "다")
            view.windowResignedKey()
            XCTAssertFalse(view.hasMarkedText())
            view.unmarkText()
            type(view, committed: nil, composing: "한")
            XCTAssertEqual(view.window?.makeFirstResponder(nil), true)
            XCTAssertEqual(try deliver(fixture, session), ["TEXTINPUT 감사합니", "TEXTINPUT 다한"])
        }
    }

    /// A PC keyboard's 한/영 and 한자 keys, and a Japanese Mac's 英数 and かな: macOS gives them U+0010 as a character.
    func testInputModeKeysTypeNothingInWindows() throws {
        try withOrderedDisplay { view, session, fixture in
            for code: UInt16 in [0x66, 0x68] {
                view.keyDown(with: try key("\u{10}", code: code, flags: []))
                view.keyUp(with: try key("\u{10}", code: code, flags: [], type: .keyUp))
            }
            XCTAssertEqual(try deliver(fixture, session), [])
        }
    }

    /// Caps Lock (or 한/영) switching the Mac's input source: the input method commits its syllable outside any key event.
    func testSwitchingTheInputSourceWhileComposingSendsTheSyllableOnce() throws {
        try withOrderedDisplay { view, session, fixture in
            type(view, committed: "안", composing: "녕")
            view.flagsChanged(with: try modifier(0x39, flags: .capsLock))
            view.insertText("녕", replacementRange: NSRange(location: NSNotFound, length: 0))
            NotificationCenter.default.post(name: NSTextInputContext.keyboardSelectionDidChangeNotification,
                                            object: view.inputContext)
            view.flagsChanged(with: try modifier(0x39, flags: []))
            XCTAssertEqual(try deliver(fixture, session), ["TEXTINPUT 안", "TEXTINPUT 녕"])
        }
    }

    func testTargetChangeStillDiscards() throws {
        try withOrderedDisplay { view, session, fixture in
            type(view, committed: nil, composing: "한")
            session.cancelOrderedInputTarget()
            view.refreshFrame(at: 1)
            XCTAssertFalse(view.hasMarkedText())
            session.poll()
            XCTAssertFalse(try fixture.commands().contains { $0.hasPrefix("TEXTINPUT ") })
        }
    }

    // MARK: - Helpers

    /// Option with the left Option key's device bit (NX_DEVICELALTKEYMASK).
    private let leftOption = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)

    private func type(_ view: FBLayerView, committed: String?, composing: String) {
        if let committed { view.insertText(committed, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        view.setMarkedText(composing, selectedRange: NSRange(location: composing.utf16.count, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
    }

    /// Acknowledges each ordered command as the agent would and returns them as `VERB value`.
    private func deliver(_ fixture: HvfRuntimeKeyboardDraftFixture, _ session: HvfEngineSession) throws -> [String] {
        var sent: [String] = []
        var seen = negotiated
        while true {
            session.poll()
            session.poll()
            let commands = try fixture.commands()
            guard commands.count > seen else { return sent }
            for command in commands[seen...] {
                let words = command.split(separator: " ").map(String.init)
                guard words.count == 3, let data = Data(base64Encoded: words[2]) else { XCTFail(command); return sent }
                let value = String(decoding: data, as: UTF8.self)
                let event: HvfOrderedInputQueue.Event = switch words[0] {
                case "TEXTINPUT": .text(value)
                case "KEYINPUT": .key(value)
                default: .pointer(value)
                }
                let count = try XCTUnwrap(HvfGuestInputEncoding(event)?.insertedEventCount, command)
                sent.append(words[0] + " " + value)
                let label = words[0] + " " + words[1]
                try fixture.appendLog("BVAGENT CMD \(label) exit=0\nBVINPUT_INSERTED \(words[1]) \(count)\nBVAGENT END \(label)\n")
            }
            seen = commands.count
        }
    }

    private func acknowledgePaste(_ command: String, _ fixture: HvfRuntimeKeyboardDraftFixture) throws {
        let range = try XCTUnwrap(command.range(of: "BVPASTE_READY [0-9A-Fa-f-]{36}", options: .regularExpression))
        try fixture.appendLog("BVAGENT CMD \(command) exit=0\n\(command[range])\nBVAGENT END \(command)\n")
    }

    private func key(_ characters: String, ignoring: String? = nil, code: UInt16,
                     flags: NSEvent.ModifierFlags, isARepeat: Bool = false,
                     type: NSEvent.EventType = .keyDown) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: ignoring ?? characters,
            isARepeat: isARepeat, keyCode: code))
    }

    private func modifier(_ code: UInt16, flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
            keyCode: code))
    }

    private func mouse(_ type: NSEvent.EventType, flags: NSEvent.ModifierFlags, pressure: Float) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 120, y: 60), modifierFlags: flags,
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: pressure))
    }

    private func click() throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 100, y: 50), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func withOrderedDisplay(
        _ body: (FBLayerView, HvfEngineSession, HvfRuntimeKeyboardDraftFixture) throws -> Void
    ) throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try withDisplay(fixture) { view, session in
            try fixture.negotiateOrderedInput(session, modifierChords: true)
            XCTAssertTrue(view.guestModifierChords)
            negotiated = try fixture.commands().count
            try body(view, session, fixture)
        }
    }

    /// A display in a window with the view as first responder, as key equivalents need.
    private func withDisplay(_ fixture: HvfRuntimeKeyboardDraftFixture,
                             _ body: (FBLayerView, HvfEngineSession) throws -> Void) throws {
        var frame = Data(count: 68)
        for (offset, value): (Int, UInt32) in [(0, 0x42564642), (8, 1), (12, 1), (16, 4), (24, 2)] {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { frame.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        try frame.write(to: fixture.evidence.appendingPathComponent("display.fb"))
        try fixture.withSession { session in
            let view = FBLayerView(session: session)
            defer { view.teardown() }
            view.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
            let window = NSWindow(contentRect: view.frame, styleMask: [], backing: .buffered, defer: true)
            window.contentView = view
            defer { window.contentView = nil }
            XCTAssertTrue(window.makeFirstResponder(view))
            view.refreshFrame(at: 0)
            XCTAssertTrue(view.guestInputAvailable)
            try body(view, session)
        }
    }
}
#endif
