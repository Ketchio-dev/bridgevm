import Foundation

extension HvfEngineSession {
    /// Writes events Windows inserted nothing of on the ordered route (a lock, sign-in or UAC screen, where the
    /// agent's SendInput inserts nothing but the VMM's keyboard and mouse still work) to input.ctl, in their
    /// original order and before any later input, through the paths legacy input takes: text as HID keys or a
    /// clipboard paste, input that arrives behind a pending paste held for it, a press cancelling that paste. An
    /// event that cannot be re-sent ends the replay: later keys could act on text that never arrived (an Enter after
    /// a paste too large for the clipboard command), so the rest is discarded, as replayDisplayInput does. A held key is
    /// not held again here, where its press could wait behind a paste after its release went: the press goes as a tap
    /// and the release not at all (one the agent inserted the press of goes up through the ordered route's cleanup); the
    /// next Mac repeat of a key still held holds it on input.ctl.
    func resendOnLegacy(_ events: [HvfOrderedInputQueue.Event]) {
        var lost = 0
        for (index, event) in events.enumerated() {
            let sent: Bool
            switch event {
            case let .key(command):
                if command.hasPrefix(HvfModifierChord.up) { continue }
                let key = HvfModifierChord.heldAction(command) ?? command
                // A captured mouse's held key: a tap of it would type into the sign-in or UAC screen.
                if key != command, HvfModifierChord.isCharacter(key) || HvfModifierChord.modifiers.contains(key) { continue }
                sent = legacyPaste.pending != nil ? legacyPaste.hold(.key(key)) : appendLiveInput("KEY " + key)
            case let .text(text, draft):
                if legacyPaste.pending != nil {
                    sent = legacyPaste.hold(.text(text, draft: draft))
                } else {
                    let result = sendLegacyText(text, draft: draft)
                    if result == .legacyAttempted { draft?.onSent?() }
                    sent = result != .refused
                }
            case let .pointer(pointer):
                if let line = Self.legacyPointerLine(pointer) {
                    if ["click:", "press:", "right-click:", "right-press:"].contains(where: line.hasPrefix) {
                        cancelPendingPaste("pointer pressed")
                    }
                    sent = appendLiveInput("POINTER " + line)
                    // A later mouse-up can arrive either in this replay or directly on the HID route.
                    if sent, let place = line.split(whereSeparator: { $0 == ":" || $0 == "@" }).last {
                        lastLegacyPlace = String(place)
                    }
                } else if HvfPointerInputEncoding.secondDisplayPlace(pointer) != nil,
                          canReleaseLegacyDrag(String(pointer.prefix { $0 != ":" })) {
                    sent = appendLiveInput("POINTER release:" + lastLegacyPlace)
                } else {
                    lost += 1
                    continue
                }
            }
            if !sent {
                append(.unknown("ordered input fallback stopped: an event could not be re-sent, "
                    + "\(events.count - index - 1) later events discarded"))
                return
            }
        }
        if lost > 0 { append(.unknown("ordered input fallback: \(lost) of \(events.count) events could not be re-sent")) }
    }

    /// The HID mouse releases its whole bitmap. An up for a skipped second-display press must not end another drag.
    func canReleaseLegacyDrag(_ verb: String) -> Bool {
        switch inputDriver.router.legacyHeldButtons {
        case 1: return verb == "release" || verb == "releaseall"
        case 2: return verb == "rightrelease" || verb == "releaseall"
        default: return false
        }
    }

    /// The input.ctl form of an ordered pointer event without its held modifiers (the HID route has none), or nil
    /// for what the VMM's mouse cannot do: the second display, the middle button, a captured mouse, and a scroll of
    /// less than one vertical notch.
    static func legacyPointerLine(_ pointer: String) -> String? {
        let fields = pointer.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count >= 2, !fields[1].hasSuffix("here"),
              HvfPointerInputEncoding.secondDisplayPlace(pointer) == nil else { return nil }
        if fields[0] == "scrollunits" {
            let parts = fields[1].split(separator: "@")
            guard parts.count == 2, let vertical = parts[0].split(separator: ",").first.flatMap({ Int($0) }) else { return nil }
            let notches = max(-127, min(127, vertical / HvfScrollAccumulator.notch))
            return notches == 0 ? nil : "scroll:\(notches)@\(parts[1])"
        }
        let verbs = ["move": "move", "click": "click", "press": "press", "releaseall": "release",
                     "release": "release", "rightrelease": "release", "middlerelease": "release",
                     "rightclick": "right-click", "rightpress": "right-press", "scroll": "scroll"]
        return verbs[String(fields[0])].map { "\($0):\(fields[1])" }
    }
}
