import Foundation

extension HvfClipboardPaste {
    /// Refuses before the control write so the caller keeps the draft rather than losing the
    /// text to a guest failure. CLIPPASTE uses the guest control line without a shell.
    @MainActor func fitsGuestCommandLine(text: String, reportingTo session: HvfEngineSession) -> Bool {
        // The relay carries base64 like TEXTINPUT. Check the raw bytes before padding.
        let direct = command.hasPrefix("CLIPPASTE ")
        let length = direct ? text.utf8.count : command.utf8.count
        let limit = direct ? HvfOrderedInputQueue.maximumBytes : Self.maximumCommandCharacters
        guard length > limit else { return true }
        let line = direct ? "guest input (\(length)/\(limit) UTF-8 bytes)" : "guest cmd.exe command line (\(length)/\(limit) characters)"
        session.append(.unknown("clipboard paste refused: text too long for the \(line); send shorter text"))
        return false
    }
}
