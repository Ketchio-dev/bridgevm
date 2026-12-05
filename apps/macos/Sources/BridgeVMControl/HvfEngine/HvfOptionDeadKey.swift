#if canImport(AppKit)
import AppKit
import Carbon.HIToolbox

extension HvfHostKeyCommand {
    /// Left ⌥N on a German, Swiss German or French Mac keyboard is a dead key that types ~ with Space (⌥¨ on a
    /// Nordic one). macOS gives its key-down no characters, so only the layout tells: when the accent is printable
    /// ASCII, the key goes to the input method like other typing, not to Windows (en-US, no other key for it) as
    /// Alt+N. A US ⌥N (˜) is not ASCII and stays Alt+N.
    @MainActor static func optionDeadKeyTypesASCII(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.option), flags.isDisjoint(with: [.command, .control]), event.characters == "",
              let typed = deadKeyResult(event.keyCode, flags), typed.unicodeScalars.count == 1,
              let scalar = typed.unicodeScalars.first else { return false }
        return (0x21...0x7e).contains(scalar.value)
    }

    /// What this key with these modifiers types as a dead key followed by Space on the Mac's current layout, or nil
    /// when it is not a dead key there. Tests replace it.
    @MainActor static var deadKeyResult: (UInt16, NSEvent.ModifierFlags) -> String? = currentLayoutDeadKeyResult

    private static func currentLayoutDeadKeyResult(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
        return deadKeyResult(keyCode, flags, layout: source)
    }

    static func deadKeyResult(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags, layout source: TISInputSource) -> String? {
        guard let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let layout = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        // UCKeyTranslate takes the Carbon modifier bits (cmdKey, shiftKey, optionKey...) shifted down a byte.
        var carbon = 0
        if flags.contains(.command) { carbon |= cmdKey }
        if flags.contains(.shift) { carbon |= shiftKey }
        if flags.contains(.capsLock) { carbon |= alphaLock }
        if flags.contains(.option) { carbon |= optionKey }
        if flags.contains(.control) { carbon |= controlKey }
        return layout.withUnsafeBytes { bytes -> String? in
            guard let keyboard = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            var deadKeyState: UInt32 = 0, length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            func translate(_ code: Int, _ modifiers: Int) -> Bool {
                UCKeyTranslate(keyboard, UInt16(code), UInt16(kUCKeyActionDown), UInt32(modifiers >> 8 & 0xff),
                               UInt32(LMGetKbdType()), 0, &deadKeyState, 4, &length, &characters) == noErr
            }
            // A dead key types nothing and leaves a state; Space then types its accent alone.
            guard translate(Int(keyCode), carbon), length == 0, deadKeyState != 0,
                  translate(kVK_Space, 0), length > 0 else { return nil }
            return String(utf16CodeUnits: characters, count: length)
        }
    }
}
#endif
