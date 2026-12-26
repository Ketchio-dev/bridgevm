#if canImport(AppKit)
import AppKit

/// A bare Command or Option tap: pressed with no other modifier down and released before any key,
/// click, other modifier or focus loss. Left Command is the Windows key in both 'Command key' modes
/// and Option is Alt. Right Command (0x36) never taps: Korean users often make it the 한/영 key, and
/// each language switch would open Start; its chords still map as usual. Guest chords, and the
/// modifiers a click or scroll carries (HvfPointerModifiers.swift), are whole press-and-release
/// requests, so the guest never keeps a modifier down; losing focus only has to forget a pending tap here.
struct HvfModifierTap {
    private var armed: (tap: String, keyPresses: UInt32, target: HvfTextInputTargetIdentity?)?
    private static let taps: [UInt16: String] = [0x37: "win", 0x3a: "alt", 0x3d: "alt"]

    /// The guest action this flags change completes, if any. `keyPresses` counts every key pressed on the Mac:
    /// a system shortcut or another app's hotkey (⌘F3, ⌘Tab left with Esc) reaches no view, so between them
    /// Command only goes down and up here.
    /// A release after Windows restarts must not open Start or activate Alt in the new desktop.
    mutating func changed(keyCode: UInt16, flags: NSEvent.ModifierFlags, target: HvfTextInputTargetIdentity? = nil,
                          keyPresses: UInt32 = CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown))
        -> String? {
        let down = flags.intersection([.command, .option, .control, .shift])
        let tap = Self.taps[keyCode], pending = armed
        armed = nil
        if let tap, down == (tap == "win" ? .command : .option) {
            armed = (tap, keyPresses, target)
            return nil
        }
        guard let tap, let pending, pending == (tap, keyPresses, target), down.isEmpty else { return nil }
        return tap
    }

    mutating func cancel() { armed = nil }
}
#endif
