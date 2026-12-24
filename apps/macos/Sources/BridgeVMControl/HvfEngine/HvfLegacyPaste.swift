import Foundation

/// A legacy clipboard paste awaiting its guest marker, and the live-display input typed behind it.
///
/// Nothing may overtake the paste's delayed `KEY ctrl+v`, so the session refuses input meanwhile.
/// The draft box keeps refused text; a display keystroke has nowhere to stay, so it waits here and
/// replays in order after that `KEY ctrl+v`. Any other end of the paste (failure, expiry, guest
/// reset, pointer press, target change, stop, attach, owned boot) discards it with the paste.
struct HvfLegacyPasteState {
    enum Input: Equatable {
        case key(String)
        case text(String, draft: HvfTextDraftDelivery? = nil)
    }

    /// Entries after merging; far more than a paste round trip of typing (a paste expires in 30 s).
    static let maximumBacklog = 256

    var pending: HvfClipboardPaste?
    private(set) var backlog: [Input] = []

    /// Adjacent text merges into one later paste while that paste still fits the guest cmd.exe
    /// line, and therefore the 64 KiB control line. False when a new entry would exceed the bound.
    mutating func hold(_ input: Input) -> Bool {
        if case let .text(next, nil) = input, case let .text(last, nil)? = backlog.last, Self.fits(last + next) {
            backlog[backlog.count - 1] = .text(last + next)
            return true
        }
        guard backlog.count < Self.maximumBacklog else { return false }
        backlog.append(input)
        return true
    }

    /// Ends the pending paste and returns its backlog; only a successful `KEY ctrl+v` replays it.
    ///
    /// Moves the backlog out rather than copying it and then resetting `self`: Swift 6.1.2 -O (Xcode 16.4, the
    /// release toolchain) retained that copy only after the reset had freed the array, so the held keys
    /// were lost or read from freed memory.
    mutating func finish() -> [Input] {
        var held: [Input] = []
        swap(&held, &backlog)
        pending = nil
        return held
    }

    /// The log line for a paste dropped before its `KEY ctrl+v`; nil when none was pending.
    mutating func cancel(_ reason: String) -> String? {
        guard pending != nil else { return nil }
        return "clipboard paste canceled: \(reason)" + Self.discarded(finish())
    }

    static func discarded(_ backlog: some Collection) -> String {
        backlog.isEmpty ? "" : "; discarded \(backlog.count) held display input entries"
    }

    private static func fits(_ text: String) -> Bool {
        let paste = HvfClipboardPaste(base64: Data(text.utf8).base64EncodedString(), now: Date())
        return paste.command.utf8.count <= HvfClipboardPaste.maximumCommandCharacters
    }
}

extension HvfEngineSession {
    func clipboardPaste(base64: String, preferRelay: Bool = false) -> HvfClipboardPaste {
        // An attachment may still use an older helper. An owned boot starts this app's relay.
        let transport: HvfClipboardPaste.Transport = inputDriver.router.eligible
            ? (preferRelay ? .relay : .relayForLongText) : .shell
        // Its answer budget runs on guestNow(), as the ordered route's receipts do: Windows stops while the
        // Mac sleeps, and on the wall clock a paste it then finished had expired at wake.
        return HvfClipboardPaste(base64: base64, now: guestNow(), transport: transport)
    }

    /// Live-display admission. False means a refused route, failed write, or full paste backlog.
    func sendDisplayInput(_ input: HvfLegacyPasteState.Input) -> Bool {
        guard legacyPaste.pending != nil else { return deliverDisplayInput(input) }
        if case let .text(text, draft) = input, let base64 = HvfTextInputPlan.clipboardBase64(for: text) {
            let request = clipboardPaste(base64: base64, preferRelay: draft?.multiline == true)
            guard request.fitsGuestCommandLine(text: text, reportingTo: self) else { return false }
        }
        if legacyPaste.hold(input) { return true }
        append(.unknown("display input refused: \(HvfLegacyPasteState.maximumBacklog) entries already wait for a clipboard paste"))
        return false
    }

    /// Runs right after the acknowledged paste's `KEY ctrl+v`. Text that starts another paste holds
    /// the rest behind it. A refused replay drops the rest: later keys such as Backspace or Enter
    /// would otherwise act on text the guest never received.
    func replayDisplayInput(_ backlog: [HvfLegacyPasteState.Input]) {
        for (index, input) in backlog.enumerated() {
            if legacyPaste.pending != nil {
                for rest in backlog[index...] { _ = legacyPaste.hold(rest) } // never more than it held
                return
            }
            guard deliverDisplayInput(input) else {
                append(.unknown("display input replay stopped" + HvfLegacyPasteState.discarded(backlog[(index + 1)...])))
                return
            }
        }
    }

    /// Text other than printable ASCII reaches Windows only through the agent: typed on the ordered route,
    /// or as a clipboard paste, while a Stop waits for Windows too. Before the agent runs (the sign-in screen after
    /// a boot) it is refused, and on a secure desktop or after a request Windows never confirmed (`fallback`: the
    /// lock screen, a UAC prompt, basic input) it would go through the Windows clipboard. The display view then
    /// keeps the Mac's input source to Roman layouts.
    var guestTakesNonASCIIText: Bool {
        guard serviceStarted, guestTakesInput else { return false }
        return !inputDriver.router.fallback
    }

    /// Whether `text` sent now reaches the guest before a pointer event sent after it: on the ordered
    /// route, or as HID keys in input.ctl. A clipboard paste completes later and a press cancels it.
    func displayTextPrecedesPointer(_ text: String) -> Bool {
        guard legacyPaste.pending == nil else { return false }
        if inputDriver.router.eligible, !inputDriver.router.fallback, inputDriver.router.state == .ready { return true }
        return HvfTextInputPlan.clipboardBase64(for: text) == nil
    }

    @discardableResult
    private func deliverDisplayInput(_ input: HvfLegacyPasteState.Input) -> Bool {
        switch input {
        case let .key(action): return sendKey(action)
        case let .text(text, draft):
            let result = sendText(text, draft: draft)
            if result == .legacyAttempted { draft?.onSent?() }
            return result != .refused
        }
    }
}
