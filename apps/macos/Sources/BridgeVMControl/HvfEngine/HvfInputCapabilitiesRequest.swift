import Foundation

/// What an agent may add to the base v3 input (text, the base keys, pointer clicks and notches), each with its own
/// marker line `<verb> <id> <token>` after BVINPUT_CAPS. A host ignores a marker it does not know.
enum HvfInputCapability: String {
    case shiftEnterSpace = "BVINPUT_KEYS SHIFT_ENTER_SPACE"
    /// HvfControlChordKeys.extended.
    case controlChords = "BVINPUT_CHORDS CTRL_SHIFT_CHORDS"
    /// Any modifiers plus a key and a bare modifier tap (HvfModifierChord); the agent builds every key then.
    case modifierChords = "BVINPUT_CHORDS MODIFIER_CHORDS"
    case printScreen = "BVINPUT_KEYS PRINTSCREEN"
    /// A held key's halves, `down:<key>` and `up:<key>` (HvfModifierChord.down); an older agent taps every key.
    case keyHold = "BVINPUT_KEYS HOLD"
    /// `down:w` and `up:w`: a character key held by itself, for a captured mouse's games (HvfMouseCapture).
    case physicalKeys = "BVINPUT_KEYS PHYSICAL"
    /// `scrollunits:<v>,<h>@<x>x<y>` (HvfPointerScrollEncoding); an older agent takes `scroll:` notches only.
    case scrollUnits = "BVINPUT_POINTER SCROLL_UNITS"
    /// A pointer action's held-modifier field (`press:<x>x<y>:cs`, HvfPointerInputEncoding).
    case pointerModifiers = "BVINPUT_POINTER MODIFIERS"
    /// `middlepress`, `middlerelease` and `middleclick`; `releaseall` then lifts the middle button too.
    case middleButton = "BVINPUT_POINTER MIDDLE"
    /// `backpress`, `backrelease`, `forwardpress` and `forwardrelease`: a mouse's back and forward buttons.
    case xButtons = "BVINPUT_POINTER XBUTTONS"
    /// `moveby:<dx>,<dy>`, and `here` for a button's or scroll's position (HvfMouseCapture).
    case relativePointer = "BVINPUT_POINTER RELATIVE"
    /// `CARET <id>` answers where the guest's text caret is (HvfGuestCaret.swift).
    case caret = "BVINPUT_TEXT CARET"
    /// A text request may use the queued editor-dispatch extension.
    case queuedTextDispatch = "BVINPUT_TEXT QUEUED_DISPATCH"
    /// Guest Tools can do the single-line fallback in the same request.
    case textFallback = "BVINPUT_TEXT FALLBACK"
}

/// Negotiates encoding support only, not foreground access or text consumption. A restart ends the request with the
/// stream that sent it (HvfNegotiatedInputStream.poll).
struct HvfInputCapabilitiesRequest {
    enum Failure: Equatable { case unsupported, invalidReceipt }
    enum Outcome: Equatable { case supported, failed(Failure) }
    private enum Phase { case header, base, markers, supported, failed }

    var command: String { "INPUTCAPS \(id)" }
    private let id: String
    private var phase = Phase.header
    private var markers: Set<HvfInputCapability> = []

    init(id: UUID = UUID()) { self.id = id.uuidString }

    /// Only a completed receipt grants anything.
    func takes(_ capability: HvfInputCapability) -> Bool { phase == .supported && markers.contains(capability) }

    func supports(_ event: HvfOrderedInputQueue.Event) -> Bool {
        guard phase == .supported else { return false }
        if case let .pointer(pointer) = event {
            let fields = pointer.split(separator: ":", omittingEmptySubsequences: false)
            return (takes(.scrollUnits) || fields[0] != "scrollunits") && (takes(.pointerModifiers) || fields.count < 3)
                && (takes(.middleButton) || !fields[0].hasPrefix("middle"))
                && (takes(.xButtons) || !(fields[0].hasPrefix("back") || fields[0].hasPrefix("forward")))
                && (takes(.relativePointer) || !(fields[0] == "moveby" || fields.count > 1 && fields[1].hasSuffix("here")))
        }
        guard case let .key(command) = event else { return true }
        let key = HvfModifierChord.heldAction(command) ?? command
        guard takes(.keyHold) || key == command else { return false }
        if HvfModifierChord.isCharacter(key) { return key != command && takes(.physicalKeys) }
        // An agent without the marker refuses Print Screen, so it never gets it; in a chord the generic marker too.
        if key.split(separator: "+").last.map(String.init) == HvfModifierChord.printScreen {
            return takes(.printScreen) && (takes(.modifierChords) || key == HvfModifierChord.printScreen)
        }
        guard !takes(.modifierChords) else { return true }
        if ["shift+enter", "shift+space"].contains(key) { return takes(.shiftEnterSpace) }
        if HvfControlChordKeys.extended.contains(key) { return takes(.controlChords) }
        return HvfModifierChord.isBase(key)
    }

    /// Nil until the receipt ends, and after it did.
    mutating func consume(lines: [String]) -> Outcome? {
        for line in lines where phase != .supported && phase != .failed {
            if let failure = read(line.hasSuffix("\r") ? String(line.dropLast()) : line) {
                phase = .failed
                return .failed(failure)
            }
            if phase == .supported { return .supported }
        }
        return nil
    }

    private mutating func read(_ line: String) -> Failure? {
        let header = "BVAGENT CMD \(command) exit="
        let body = HvfGuestLine.text(line) // the markers; header and END are host records
        if line.hasPrefix(header) {
            guard phase == .header else { return .invalidReceipt }
            guard line == header + "0" else { return .unsupported }
            phase = .base
        } else if body.hasPrefix("BVINPUT_CAPS \(id) ") {
            // Guest bytes: bounded, version 3 with all three inputs and the 64 KiB limit; extra keywords are ignored.
            let fields = body.split(separator: " ")
            guard phase == .base, body.utf8.count <= 512, fields.count >= 7, fields[2] == "3",
                  Set(fields.dropFirst(3)).isSuperset(of: ["TEXTINPUT", "KEYINPUT", "POINTERINPUT", "65536"]) else {
                return .invalidReceipt
            }
            phase = .markers
        } else if line == "BVAGENT END \(command)" {
            guard phase == .markers else { return .invalidReceipt }
            phase = .supported
        } else if phase == .markers {
            // A marker only ever grants its own keys: a foreign, early, repeated or misspelled one is ignored
            // instead of failing the whole handshake (which would leave the guest with no typed input at all).
            let fields = body.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            if fields.count == 3, fields[1] == id, let marker = HvfInputCapability(rawValue: "\(fields[0]) \(fields[2])") {
                markers.insert(marker)
            }
        }
        return nil
    }
}
