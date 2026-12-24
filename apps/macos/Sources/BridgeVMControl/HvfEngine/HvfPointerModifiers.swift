#if canImport(AppKit)
import AppKit

extension HvfHostKeyMapping {
    /// The guest modifiers held for one pointer action (HvfPointerInputEncoding's `c`, `a`, `s` field),
    /// mapped as keys are: Control is Ctrl, Option is Alt, Shift is Shift, and in 'Mac shortcuts' Command is Ctrl
    /// (⌘-click is Ctrl+click). In 'Windows key' Command is left out: a Windows key that comes up after
    /// a click opens Start, and Win+click means nothing else. Caps Lock and Fn are not modifiers here.
    func pointerModifiers(_ flags: NSEvent.ModifierFlags) -> String {
        let ctrl = flags.contains(.control) || flags.contains(.command) && commandKey == .mac
        return [ctrl ? "c" : "", flags.contains(.option) ? "a" : "", flags.contains(.shift) ? "s" : ""].joined()
    }
}

extension HvfEngineSession {
    /// Whether the guest takes the middle button now: only an agent that advertised it.
    var guestMiddleButton: Bool { inputDriver.router.takes(.middleButton) }
    /// Whether the guest takes a mouse's back and forward buttons: only an agent that advertised them.
    var guestXButtons: Bool { inputDriver.router.takes(.xButtons) }
}
#endif
