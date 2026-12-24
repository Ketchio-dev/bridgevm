import Foundation

/// Local submission outcomes do not establish guest delivery or consumption.
enum HvfTextInputSubmission: Equatable {
    case refused
    case acceptedForProcessing
    /// The existing ASCII path attempted its writes without an acknowledgment.
    case legacyAttempted
}

extension HvfEngineSession {
    var textInputTarget: HvfTextInputTargetIdentity { .init(owner: ObjectIdentifier(self), generation: inputDriver.textInputGeneration, binding: inputBinding) }

    /// Windows keeps its input while a Stop waits for it to shut down: the user may still have to save
    /// or answer Windows' "apps are preventing shutdown" screen. Force Stop or cancellation ends that.
    /// A Stop keeps an open ordered channel but never opens one: a new negotiation would write to a
    /// control file the Stop may have found replaced. Until then input uses the legacy device path.
    var guestTakesInput: Bool {
        if case .connected = connectionState { return true }
        return stopWaitsForWindows && inputDriver.router.activated
    }

    var inputBinding: [String] {
        [config.targetDiskPath, config.uefiVarsPath, config.evidenceDir, config.ctlFilePath]
    }

    func resetObservedInput() {
        legacyPaste = HvfLegacyPasteState()
        heldKeys = HvfHeldKeys()
        inputDriver.attachUnknown(binding: inputBinding)
    }

    func beginOwnedInputBoot() {
        if ownedProcessIdentity != nil { liveInputFile.pin(in: config.evidenceDir) }
        legacyPaste = HvfLegacyPasteState()
        heldKeys = HvfHeldKeys()
        // Linux has no agent route to wait for: every key, chord and click takes the VMM's own keyboard and mouse.
        if isLinuxGuest { inputDriver.attachUnknown(binding: inputBinding) }
        else { inputDriver.beginOwnedBoot(binding: inputBinding) }
    }

    /// Pause, Stop, teardown and the display's other target changes (focus loss keeps queued input: displayLostFocus);
    /// held keys and buttons go up.
    func cancelOrderedInputTarget() {
        cancelPendingPaste("input target changed")
        releaseHeldKeysForTargetChange()
        inputDriver.cancelTarget()
    }

    /// Drops a legacy paste before its delayed `KEY ctrl+v` can reach a different guest target.
    func cancelPendingPaste(_ reason: String) {
        if let message = legacyPaste.cancel(reason) { append(.unknown(message)) }
    }

    @discardableResult
    func sendToolbarKey(_ action: String) -> Bool {
        sendDisplayInput(.key(action))
    }

    @discardableResult func sendKey(_ action: String) -> Bool {
        guard !pause.holdsInput else { return false }
        guard legacyPaste.pending == nil else { append(.unknown("key input refused: clipboard paste pending")); return false }
        // Held keys go up first, each on its own route, so none stays down behind Windows' secure desktop.
        if HvfGuestInputEncoding.isSecureAttention(action) { releaseHeldKeys() }
        let admission = inputDriver.route(.key(action), binding: inputBinding)
        guard admission == .legacy else { return admission == .queued }
        return appendLiveInput("KEY \(action)")
    }

    @discardableResult
    func sendText(_ value: String, draft: HvfTextDraftDelivery? = nil) -> HvfTextInputSubmission {
        guard !guiStartCleanupOnly, !pause.holdsInput else { return .refused }
        guard legacyPaste.pending == nil else { append(.unknown("text input refused: clipboard paste pending")); return .refused }
        guard !value.isEmpty else { return .refused }
        switch inputDriver.route(.text(value, draft: draft), binding: inputBinding) {
        case .queued: return .acceptedForProcessing
        case .refused: return .refused
        case .legacy: return sendLegacyText(value, draft: draft)
        }
    }

    /// Text on input.ctl: HID keys for printable ASCII, a clipboard paste for anything else.
    @discardableResult func sendLegacyText(_ value: String, draft: HvfTextDraftDelivery? = nil) -> HvfTextInputSubmission {
        let plan = HvfTextInputPlan.make(for: value)
        for chunk in plan.hidChunks {
            guard appendLiveInput("KEY text-hex:\(chunk)") else { return .refused }
        }
        if let base64 = plan.clipboardBase64 {
            guard serviceStarted, guestTakesInput else {
                append(.unknown("clipboard paste refused: guest service is not connected")); return .refused
            }
            var request = clipboardPaste(base64: base64, preferRelay: draft?.multiline == true)
            guard request.fitsGuestCommandLine(text: value, reportingTo: self), sendInputLine(request.command) else { return .refused }
            if let draft { request.onPasteSent = { draft.onSent?() } }
            legacyPaste.pending = request
            return .acceptedForProcessing
        }
        return .legacyAttempted
    }

    func finishLegacyPaste(lines: [String]) {
        guard let ready = legacyPaste.pending?.consume(lines: lines, now: guestNow()) else { return }
        let onPasteSent = legacyPaste.pending?.onPasteSent
        let backlog = legacyPaste.finish()
        if ready, case .connected = connectionState {
            if appendLiveInput("KEY ctrl+v") {
                onPasteSent?()
                replayDisplayInput(backlog)
            }
            else { append(.unknown("display input replay stopped" + HvfLegacyPasteState.discarded(backlog))) }
        } else { append(.unknown("clipboard paste failed, expired or canceled" + HvfLegacyPasteState.discarded(backlog))) }
    }
}
