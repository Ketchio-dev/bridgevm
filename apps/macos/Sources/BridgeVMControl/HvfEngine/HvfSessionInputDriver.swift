import Foundation

@MainActor
final class HvfSessionInputDriver {
    var onPoll: (() -> Void)?
    var onDiagnostic: ((String) -> Void)?
    /// Each admission with the queue depth before and after it, and each stream update, for the session's
    /// `app ordered input:` record (HvfOrderedInputRecord.swift); observing never changes the routing.
    var onAdmission: ((HvfNegotiatedInputStream.Admission, _ held: Int, _ depth: Int) -> Void)?
    var onUpdate: ((HvfAcknowledgedInputStream.Update?) -> Void)?
    /// Writes events the guest inserted nothing of, or Ctrl+Alt+Delete held behind ordered input and the input after
    /// it, to input.ctl, in this order, before any later input is routed.
    var onLegacyReplay: (([HvfOrderedInputQueue.Event]) -> Void)?
    /// Writes one input.ctl line the switch waits on (HvfLegacyInputActivity.barrier), after any replay.
    var onLegacyBarrier: ((String) -> Void)?
    /// Keyboard and mouse went basic (Windows never confirmed a request, so input takes input.ctl until an agent
    /// restart or guest reset re-arms the ordered route) or came back in full. Observing never changes routing.
    var onInputStoppedChange: ((Bool) -> Void)?
    private var reportedStopped = false
    /// The clock of the receipt deadlines; the session's leaves paused time out (HvfGuestRunClock).
    var now: () -> Date = Date.init
    private(set) var router = HvfSessionInputRouter()
    private(set) var textInputGeneration = UUID()
    private var timer: Timer?
    private var fallbackReported = false // since the last insertion
    /// Control lines held behind the input routed before them (`sendAfterInput`): the ordered events still `ahead`,
    /// the input.ctl lines the VMM must take first (`legacy`, HvfLegacyInputActivity.written) and since when it has.
    private struct HeldLine { let line: String; var ahead: Int; var legacy: Int; var taken: Date? }
    private var afterInput: [HeldLine] = []
    deinit { timer?.invalidate() }
    func beginOwnedBoot(binding: [String]) { restart(); router.beginOwnedBoot(binding: binding) }
    func attachUnknown(binding: [String]) { restart(); router.attachUnknown(binding: binding) }
    private func restart() {
        textInputGeneration = UUID(); timer?.invalidate(); timer = nil; fallbackReported = false; afterInput = []
        if reportedStopped { reportedStopped = false; onInputStoppedChange?(false) }
    }
    private func reportStopped() {
        let stopped = router.failure == .requestFailed
        guard stopped != reportedStopped else { return }
        reportedStopped = stopped
        onInputStoppedChange?(stopped)
    }
    /// Only legacy admission allows the caller to use the legacy input path.
    func route(_ event: HvfOrderedInputQueue.Event, binding: [String]) -> HvfNegotiatedInputStream.Admission {
        let held = router.count; defer { observeBindingDiscard(held: held) }
        let admission = router.route(event, binding: binding, now: now())
        onAdmission?(admission, held, router.count)
        reportStopped()
        switch admission {
        case .legacy: break
        case .refused:
            onDiagnostic?("ordered input refused: unavailable, full or changed ownership")
        case .queued:
            startPumpIfNeeded()
            onPoll?()
        }
        return admission
    }
    /// A held key's release, on the route its press took (HvfSessionInputRouter.routeKeyUp); `.refused` means nothing
    /// to send now and is no failure.
    func routeKeyUp(_ action: String, binding: [String]) -> HvfNegotiatedInputStream.Admission {
        let held = router.count; defer { observeBindingDiscard(held: held) }
        let admission = router.routeKeyUp(action, binding: binding, now: now())
        if admission == .queued {
            onAdmission?(admission, held, router.count)
            startPumpIfNeeded()
            onPoll?()
        }
        return admission
    }

    /// A control line that must not overtake input routed before it (App Windows' window verbs: Windows types into
    /// the foreground window). It goes through the poll's `send` once every ordered event ahead of it has gone in or
    /// left the ordered route, before the next event routed after it is sent, and once the VMM has taken every
    /// input.ctl line written before it and a second passed for their reports (HvfLegacyInputActivity.settle); through
    /// `send` at once when nothing is ahead. A held line at the same place, nothing routed or written between them,
    /// that `replaces` matches is dropped: a newer focus makes an older one moot.
    @discardableResult
    func sendAfterInput(_ line: String, replaces: (String) -> Bool = { _ in false }, send: (String) -> Bool) -> Bool {
        let ahead = router.count, legacy = router.legacy.written
        if let last = afterInput.last, last.ahead == ahead, last.legacy == legacy, replaces(last.line) { afterInput.removeLast() }
        let held = HeldLine(line: line, ahead: ahead, legacy: legacy, taken: router.legacy.took(legacy))
        guard !afterInput.isEmpty || !due(held) else { return send(line) }
        afterInput.append(held)
        return true
    }

    /// A VMM that took nothing for this long, and nothing was written, still owing input.ctl lines dropped them without
    /// a line of its own (a full queue, a line too long): a held line stops waiting for them.
    static let legacyStall: TimeInterval = 5

    private func due(_ held: HeldLine) -> Bool {
        guard held.ahead <= 0 else { return false }
        guard let taken = held.taken else { return now().timeIntervalSince(router.legacy.last) >= Self.legacyStall }
        return now().timeIntervalSince(taken) >= HvfLegacyInputActivity.settle
    }

    /// `gone` events left the route in order; one that left otherwise (a cancel, a hand-back to input.ctl) lowers the
    /// count, which bounds what can still be ahead.
    private func sendDueAfterInput(gone: Int, send: (String) -> Bool) {
        guard !afterInput.isEmpty else { return }
        let count = router.count
        for index in afterInput.indices {
            afterInput[index].ahead = min(afterInput[index].ahead - gone, count)
            if afterInput[index].taken == nil { afterInput[index].taken = router.legacy.took(afterInput[index].legacy) }
        }
        while let first = afterInput.first, due(first) {
            afterInput.removeFirst()
            _ = send(first.line)
            replayAhead() // what a fallback handed back after it
        }
    }

    /// Writes a fallback's events up to the first held line (all with none held) to input.ctl; the rest wait in the
    /// router, input routed after them too, until that line went. Held lines wait for the VMM to take what went.
    private func replayAhead() {
        let replay = router.takeLegacyReplay(upTo: afterInput.first.map { max($0.ahead, 0) } ?? .max)
        guard !replay.isEmpty else { return }
        onLegacyReplay?(replay)
        wroteAhead(gone: replay.count)
    }

    /// Input ahead of every held line went to input.ctl (`gone` of it from the router's count).
    private func wroteAhead(gone: Int) {
        let written = router.legacy.written
        for index in afterInput.indices {
            afterInput[index].ahead -= gone
            afterInput[index].legacy = written
            afterInput[index].taken = router.legacy.took(written)
        }
    }

    /// `line` is the input.ctl line about to be written.
    func allowLegacyWrite(_ line: String, binding: [String]) -> Bool {
        let held = router.count; defer { observeBindingDiscard(held: held) }
        return router.allowLegacyWrite(line, binding: binding, now: now())
    }

    func cancelTarget() {
        textInputGeneration = UUID()
        let cancelled = router.cancelTarget(now: now())
        onUpdate?(cancelled); reportPollUpdate(cancelled)
        startPumpIfNeeded()
        onPoll?()
    }

    /// `legacyPending`: a legacy clipboard paste still has its `KEY ctrl+v` to write (HvfSessionInputRouter.poll).
    func poll(binding: [String], serviceReady: Bool, legacyPending: Bool = false, lines: [String], send: (String) -> Bool) {
        let previous = router.state, held = router.count; defer { observeBindingDiscard(held: held) }
        var update = router.pollBatch(binding: binding, serviceReady: serviceReady, lines: lines, now: now(),
                                      legacyPending: legacyPending, send: send)
        if case let .inserted(_, draft) = update {
            onUpdate?(update)
            draft?.onSent?()
            fallbackReported = false
            sendDueAfterInput(gone: 1, send: send) // before the next request goes
            // Never reuse a receipt batch to acknowledge the next request.
            update = router.poll(binding: binding, serviceReady: serviceReady, lines: [], now: now(),
                                 legacyPending: legacyPending, send: send)
        }
        onUpdate?(update)
        if invalidatesTextInputTarget(previous: previous, lines: lines) { textInputGeneration = UUID() }
        reportPollUpdate(update, previous: previous)
        if !router.replay.isEmpty, !fallbackReported {
            if case .cancelled(.clipboardRequired, _) = update {
                onDiagnostic?("queued editor dispatch unavailable: using the Windows clipboard for multiline input")
            } else {
                onDiagnostic?("ordered input fell back to the VMM keyboard and mouse: Windows inserted none of "
                              + "\(router.replay.count) events (a lock, sign-in or UAC screen)")
            }
            fallbackReported = true
        }
        replayAhead()
        let secureAttention = router.takeSecureAttention()
        if !secureAttention.isEmpty { onLegacyReplay?(secureAttention); wroteAhead(gone: 0) }
        if let barrier = router.takeLegacyBarrier() { onLegacyBarrier?(barrier) }
        sendDueAfterInput(gone: 0, send: send)
        if router.count == 0 { timer?.invalidate(); timer = nil }
        reportStopped()
    }

    private func startPumpIfNeeded() {
        guard router.count > 0, timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.onPoll?() }
        }
    }
}
