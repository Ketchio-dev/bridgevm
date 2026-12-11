import Foundation

/// Optional keyset markers extend v3; a host ignores a separate marker keyword it predates.
struct HvfInputCapabilityReceipt {
    private enum Phase { case header, marker, end }
    var command: String { "INPUTCAPS \(id)" }
    private let id: String
    private var accepted: [String] = [], phase = Phase.header
    /// Shift+Enter/Space, the Ctrl/Shift chord set, every generic chord, raw-unit scrolling, modifiers held
    /// for a pointer action, the middle button, the text caret query, the Print Screen key, held keys and the back and
    /// forward buttons, in any order after BVINPUT_CAPS.
    private var markers: [String] {
        ["BVINPUT_KEYS \(id) SHIFT_ENTER_SPACE", "BVINPUT_CHORDS \(id) \(HvfControlChordKeys.token)",
         "BVINPUT_CHORDS \(id) \(HvfModifierChord.token)", "BVINPUT_POINTER \(id) SCROLL_UNITS",
         "BVINPUT_POINTER \(id) MODIFIERS", "BVINPUT_POINTER \(id) MIDDLE", "BVINPUT_TEXT \(id) CARET",
         "BVINPUT_KEYS \(id) PRINTSCREEN", "BVINPUT_KEYS \(id) HOLD",
         "BVINPUT_TEXT \(id) QUEUED_DISPATCH", "BVINPUT_POINTER \(id) XBUTTONS"]
    }
    /// Any modifiers plus a key and a bare modifier tap (HvfModifierChord); the agent builds every key then.
    var modifierChords: Bool { accepted.contains(markers[2]) }
    /// `scrollunits:<v>,<h>@<x>x<y>` (HvfPointerScrollEncoding); an older agent takes `scroll:` notches only.
    var scrollUnits: Bool { accepted.contains(markers[3]) }
    /// A pointer action's held-modifier field (`press:<x>x<y>:cs`, HvfPointerInputEncoding).
    var pointerModifiers: Bool { accepted.contains(markers[4]) }
    /// `middlepress`, `middlerelease` and `middleclick`; `releaseall` then lifts the middle button too.
    var middleButton: Bool { accepted.contains(markers[5]) }
    /// `CARET <id>` answers where the guest's text caret is (HvfGuestCaret.swift).
    var caret: Bool { accepted.contains(markers[6]) }
    /// A held key's halves, `down:<key>` and `up:<key>` (HvfModifierChord.down); an older agent taps every key.
    var keyHold: Bool { accepted.contains(markers[8]) }

    /// A text request may use the queued editor-dispatch extension.
    var queuedTextDispatch: Bool { accepted.contains(markers[9]) }
    /// `backpress`, `backrelease`, `forwardpress` and `forwardrelease`: a mouse's back and forward buttons.
    var xButtons: Bool { accepted.contains(markers[10]) }

    init(id: UUID) { self.id = id.uuidString }

    func supports(_ event: HvfOrderedInputQueue.Event) -> Bool {
        if case let .pointer(pointer) = event {
            let fields = pointer.split(separator: ":", omittingEmptySubsequences: false)
            return (scrollUnits || fields[0] != "scrollunits") && (pointerModifiers || fields.count < 3)
                && (middleButton || !fields[0].hasPrefix("middle"))
                && (xButtons || !(fields[0].hasPrefix("back") || fields[0].hasPrefix("forward")))
        }
        guard case let .key(command) = event else { return true }
        let key = HvfModifierChord.heldAction(command) ?? command
        guard keyHold || key == command else { return false }
        // An agent without the marker refuses Print Screen, so it never gets it; in a chord the generic marker too.
        if key.split(separator: "+").last.map(String.init) == HvfModifierChord.printScreen {
            return accepted.contains(markers[7]) && (modifierChords || key == HvfModifierChord.printScreen)
        }
        guard !modifierChords else { return true }
        if ["shift+enter", "shift+space"].contains(key) { return accepted.contains(markers[0]) }
        if HvfControlChordKeys.extended.contains(key) { return accepted.contains(markers[1]) }
        return HvfModifierChord.isBase(key)
    }

    mutating func consume(_ line: String) -> HvfInputCapabilitiesRequest.Outcome? {
        let header = "BVAGENT CMD \(command) exit="
        let body = HvfGuestLine.text(line) // the markers; header and END are host records
        if line.hasPrefix(header) {
            guard phase == .header else { return .failed(.invalidReceipt) }
            guard line == header + "0" else { return .failed(.unsupported) }
            phase = .marker
        } else if body.hasPrefix("BVINPUT_CAPS \(id) ") {
            // Guest bytes: bounded, version 3 with all three inputs and the 64 KiB limit; extra keywords are ignored.
            let fields = body.split(separator: " ")
            guard phase == .marker, body.utf8.count <= 512, fields.count >= 7, fields[2] == "3",
                  Set(fields.dropFirst(3)).isSuperset(of: ["TEXTINPUT", "KEYINPUT", "POINTERINPUT", "65536"]) else {
                return .failed(.invalidReceipt)
            }
            phase = .end
        } else if body.hasPrefix("BVINPUT_KEYS ") || body.hasPrefix("BVINPUT_CHORDS ") || body.hasPrefix("BVINPUT_POINTER ")
                    || body.hasPrefix("BVINPUT_TEXT ") {
            // A marker only ever grants its own keys: a foreign, early, repeated or misspelled one is ignored
            // instead of failing the whole handshake (which would leave the guest with no typed input at all).
            if phase == .end, markers.contains(body), !accepted.contains(body) { accepted.append(body) }
        } else if line == "BVAGENT END \(command)" {
            return phase == .end ? .supported : .failed(.invalidReceipt)
        }
        return nil
    }
}
