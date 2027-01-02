import Foundation

@MainActor
final class HvfSessionInputDriver {
    var onPoll: (() -> Void)?
    var onDiagnostic: ((String) -> Void)?
    /// Each admission with the queue depth before and after it, and each stream update, for the session's
    /// `app ordered input:` record (HvfOrderedInputRecord.swift); observing never changes the routing.
    var onAdmission: ((HvfNegotiatedInputStream.Admission, _ held: Int, _ depth: Int) -> Void)?
    var onUpdate: ((HvfOrderedInputQueue.Update?) -> Void)?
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
    /// Control lines held behind the ordered events routed before them (`sendAfterInput`), with how many are ahead.
    private var afterInput: [(line: String, ahead: Int)] = []
    var focusPending: Bool { afterInput.contains { $0.line.hasPrefix("WINFOCUS ") || $0.line.hasPrefix("WINRESTORE ") } }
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

    /// A control line that must not overtake ordered input routed before it (App Windows' window verbs: Windows types
    /// into the foreground window). It goes through the poll's `send` once every event ahead of it has gone in or left
    /// the ordered route, before the next event routed after it is sent; through `send` at once when neither input
    /// nor a held line is ahead. A held line at the same place that `replaces` matches is dropped: a newer focus
    /// makes an older one moot when there is no input between them.
    @discardableResult
    func sendAfterInput(_ line: String, replaces: (String) -> Bool = { _ in false }, send: (String) -> Bool) -> Bool {
        let ahead = router.count
        guard ahead > 0 || !afterInput.isEmpty else { return send(line) }
        if let last = afterInput.last, last.ahead == ahead, replaces(last.line) { afterInput.removeLast() }
        afterInput.append((line, ahead))
        router.sealTail() // input routed after the line stays behind it, typed text included
        return true
    }

    /// Lines held by sendAfterInput that must not go after all.
    func dropAfterInput(where unwanted: (String) -> Bool) { afterInput.removeAll { unwanted($0.line) } }

    /// `gone` events left the route in order; one that left otherwise (a cancel, a hand-back to input.ctl) lowers the
    /// count, which bounds what can still be ahead.
    private func sendDueAfterInput(gone: Int, send: (String) -> Bool) {
        guard !afterInput.isEmpty else { return }
        let count = router.count
        for index in afterInput.indices { afterInput[index].ahead = min(afterInput[index].ahead - gone, count) }
        while let first = afterInput.first, first.ahead <= 0 {
            afterInput.removeFirst()
            _ = send(first.line)
        }
    }

    /// A failed write can publish a session event, so do not hold a mutating router access
    /// across it. Omit the closure for a line already sent as part of a control batch.
    func allowLegacyWrite(_ line: String, binding: [String], write: () -> Bool = { true }) -> Bool {
        let held = router.count; defer { observeBindingDiscard(held: held) }
        guard router.admitsLegacyWrite(line, binding: binding), write() else { return false }
        router.recordLegacyWrite(line, now: now())
        return true
    }

    /// Only cleanup remains after a target change or failed request. One cancelled event can leave several
    /// releases, so replace the old count instead of just lowering it. Pause leaves even a zero for the next poll.
    private func waitForCleanup() {
        for index in afterInput.indices { afterInput[index].ahead = router.count }
    }

    func cancelTarget(beforePause send: ((String) -> Bool)? = nil) {
        textInputGeneration = UUID()
        let cancelled = router.cancelTarget(now: now())
        waitForCleanup()
        onUpdate?(cancelled); reportPollUpdate(cancelled)
        startPumpIfNeeded()
        if let send {
            if let update = router.sendPendingRelease(now: now(), send: send) { onUpdate?(update) }
        } else { onPoll?() }
    }

    /// `legacyPending`: a legacy clipboard paste still has its `KEY ctrl+v` to write (HvfSessionInputRouter.poll).
    func poll(binding: [String], serviceReady: Bool, legacyPending: Bool = false, lines: [String], send: (String) -> Bool) {
        let previous = router.state, held = router.count; defer { observeBindingDiscard(held: held) }
        if let first = afterInput.first {
            // A reset can share a batch with the next SERVICE start. Window handles belong to one Windows
            // boot, not one Guest Tools process. Don't release old commands into a new desktop's empty queue.
            if binding != router.binding || router.failure == .bindingChanged
                || lines.contains(where: HvfGuestResetRecord.matches) {
                afterInput.removeAll()
            } else if first.ahead == 0 {
                sendDueAfterInput(gone: 0, send: send) // before fresh input if the Pause write failed
            }
        }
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
        if case .cancelled = update, router.failure == .requestFailed { waitForCleanup() }
        onUpdate?(update)
        if invalidatesTextInputTarget(previous: previous, lines: lines) { textInputGeneration = UUID() }
        reportPollUpdate(update, previous: previous)
        let replay = router.takeLegacyReplay()
        if !replay.isEmpty {
            if !fallbackReported {
                if case .cancelled(.clipboardRequired, _) = update {
                    onDiagnostic?("queued editor dispatch unavailable: using the Windows clipboard for multiline input")
                } else {
                    onDiagnostic?("ordered input fell back to the VMM keyboard and mouse: Windows inserted none of "
                                  + "\(replay.count) events (a lock, sign-in or UAC screen)")
                }
                fallbackReported = true
            }
            onLegacyReplay?(replay)
        }
        let secureAttention = router.takeSecureAttention()
        if !secureAttention.isEmpty { onLegacyReplay?(secureAttention) }
        if let barrier = router.takeLegacyBarrier() { onLegacyBarrier?(barrier) }
        sendDueAfterInput(gone: 0, send: send)
        if router.count == 0 { timer?.invalidate(); timer = nil }
        reportStopped()
    }

    /// The router refuses changed ownership after discarding its queue. That path returns no stream
    /// update; expose only the discarded count to diagnostics without changing routing or polling.
    private func observeBindingDiscard(held: Int) {
        if router.failure == .bindingChanged, held > router.count {
            onUpdate?(.cancelled(.sessionChanged, discarded: held - router.count))
        }
    }

    private func startPumpIfNeeded() {
        guard router.count > 0, timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.onPoll?() }
        }
    }
}

struct HvfTextInputTargetIdentity: Equatable {
    let owner: ObjectIdentifier
    let generation: UUID
    let binding: [String]
}

extension HvfSessionInputDriver {
    func invalidatesTextInputTarget(previous: HvfNegotiatedInputStream.State, lines: [String]) -> Bool {
        (previous == .ready && router.state != .ready) || lines.contains(where: HvfSessionInputFailure.endsAgentInstance)
    }

    func reportPollUpdate(_ update: HvfOrderedInputQueue.Update?, previous: HvfNegotiatedInputStream.State? = nil) {
        if case let .cancelled(reason, discarded) = update, discarded > 0 {
            onDiagnostic?("ordered input cancelled: \(reason), discarded=\(discarded)")
        }
        if let previous, previous != .ready, router.state == .ready {
            onDiagnostic?("ordered input active: receipts confirm insertion, not application consumption")
        }
    }
}
