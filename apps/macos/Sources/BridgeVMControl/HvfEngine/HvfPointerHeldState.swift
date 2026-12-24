/// A sent press may have inserted even while its receipt is still unknown: the buttons, and the held keys (a
/// `down:<key>` half, HvfModifierChord.heldAction), that sent requests may have pressed and whose release Windows
/// has not inserted.
struct HvfPointerHeldState {
    private var buttons = 0
    private var location: String?
    private(set) var keys: [String] = []
    var release: String? { buttons == 0 ? nil : location.map { "releaseall:" + $0 } }
    /// The bit positions match the Mac button numbers used for the press.
    func holds(button: Int) -> Bool { buttons & (1 << button) != 0 }

    /// Lift only buttons we sent down. A spurious right up opens a Windows context menu.
    var releases: [HvfOrderedInputQueue.Event] {
        var events = keys.map { HvfOrderedInputQueue.Event.key(HvfModifierChord.up + $0) }
        if let location {
            let verbs = [(1, "release"), (2, "rightrelease"), (4, "middlerelease"), (8, "backrelease"),
                         (16, "forwardrelease")]
            for (mask, verb) in verbs where buttons & mask != 0 {
                events.append(.pointer(verb + ":" + location))
            }
        }
        return events
    }

    mutating func sent(_ event: HvfOrderedInputQueue.Event) {
        if case let .key(command) = event, command.hasPrefix(HvfModifierChord.down),
           let action = HvfModifierChord.heldAction(command), !keys.contains(action) { keys.append(action) }
        guard case let .pointer(command) = event else { return }
        // `<verb>:<args>[:<held modifiers>]`; the release needs only the position.
        let fields = command.split(separator: ":")
        guard fields.count >= 2 else { return }
        switch fields[0] {
        case "press", "click": buttons |= 1
        case "rightpress", "rightclick": buttons |= 2
        case "middlepress", "middleclick": buttons |= 4
        case "backpress": buttons |= 8
        case "forwardpress": buttons |= 16
        default: break
        }
        guard buttons != 0, fields[0] != "wheel", fields[0] != "moveby" else { return }
        location = fields[1].split(separator: "@").last.map(String.init) // a scroll's position follows its `@`
    }

    mutating func inserted(_ event: HvfOrderedInputQueue.Event) {
        if case let .key(command) = event, command.hasPrefix(HvfModifierChord.up),
           let action = HvfModifierChord.heldAction(command) { keys.removeAll { $0 == action } }
        guard case let .pointer(command) = event else { return }
        switch command.split(separator: ":", maxSplits: 1).first {
        case "release", "click": buttons &= ~1
        case "rightrelease", "rightclick": buttons &= ~2
        case "middlerelease", "middleclick": buttons &= ~4
        case "backrelease": buttons &= ~8
        case "forwardrelease": buttons &= ~16
        // The agent's releaseall leaves back and forward: a browser goes back at their release.
        case "releaseall": buttons &= 8 | 16
        default: break
        }
        if buttons == 0 { location = nil }
    }
}
