import Foundation

/// The ordered route of one agent instance: asks what it takes (INPUTCAPS), queues input for it, and after a failure or
/// a changed target releases what sent requests may have pressed. It never sends a user's request twice. The owner must
/// prove input.ctl drained before it is enabled (`legacyQuiescent`); once ready, the owner keeps the two routes apart
/// itself (HvfSessionInputRouter).
struct HvfNegotiatedInputStream {
    /// A failed send or rejected INPUTCAPS response leaves the stream unavailable until the next agent instance.
    enum State: Equatable {
        case disconnected, negotiating, waitingForLegacy, ready, unavailable, failed
    }
    enum Admission: Equatable { case queued, legacy, refused }
    /// The agent's own state; `state` adds what the cleanup does to it.
    private var phase = State.disconnected
    private var capability: HvfInputCapabilitiesRequest?
    private var queue = HvfOrderedInputQueue()

    /// What sent requests may have pressed and Windows has not confirmed released.
    private var held = HvfPointerHeldState()
    /// `held` before the event in flight went out; nil with none in flight.
    private var heldBeforeSent: HvfPointerHeldState?
    /// The cleanup: those releases, one at a time on the same transport, ahead of any new input.
    private var cleanup = HvfOrderedInputQueue()
    private var recovering = false, blocked = false
    /// Events that did not reach Windows, in their original order (`takeNotInserted`).
    private var notInserted: [HvfOrderedInputQueue.Event] = []

    var isRecovering: Bool { recovering && !blocked }
    var state: State { blocked ? .failed : (recovering ? .negotiating : phase) }
    var count: Int { queue.count + cleanup.count }
    /// Whether input goes to the agent now, not to the VMM.
    var usesAgent: Bool { phase == .ready }
    /// A stream that is not ready leaves its input to the VMM, which takes none of the agent's extensions.
    func takes(_ marker: HvfInputCapability) -> Bool { usesAgent && capability?.takes(marker) == true }
    /// A press Windows inserted whose release it has not, a held key's included: a `notInserted` release leaves it held.
    var owesRelease: Bool { !held.releases.isEmpty }
    /// The keys sent `down:` halves may have pressed in Windows and no `up:` has released.
    var heldKeys: [String] { held.keys }

    /// A physical mouse-up can arrive before the press goes out or after a fallback dropped it.
    /// Once cleanup takes over it supplies any necessary releases itself.
    func hasPress(button: Int, verb: String) -> Bool {
        guard state == .ready else { return false }
        return held.holds(button: button) || queue.events.contains { event in
            guard case let .pointer(value) = event else { return false }
            return value.hasPrefix(verb + ":")
        }
    }

    mutating func sealTail() { queue.sealTail() }

    mutating func enqueue(_ event: HvfOrderedInputQueue.Event, now: Date) -> Admission {
        switch state {
        case .ready: return capability?.supports(event) == true && queue.enqueue(event, now: now) ? .queued : .refused
        case .failed: return .refused
        case .disconnected, .negotiating, .waitingForLegacy, .unavailable: return recovering ? .refused : .legacy
        }
    }

    mutating func poll(serviceReady: Bool, legacyQuiescent: Bool, lines: [String],
                       now: Date, send: (String) -> Bool) -> HvfOrderedInputQueue.Update? {
        guard !blocked else { return nil }
        if recovering { return pollCleanup(serviceReady: serviceReady, lines: lines, now: now, send: send) }
        if !serviceReady { return phase == .disconnected ? nil : endAgent(.sessionChanged) }
        // Checked for the whole batch before any receipt in it: neither the handshake nor an input request
        // outlives the agent instance it was sent to.
        if lines.contains(where: HvfSessionInputFailure.endsAgentInstance) { return endAgent(.sessionChanged) }
        switch phase {
        case .disconnected:
            // Early guest services can delay the read-only query. Keep serving legacy input while waiting.
            let request = HvfInputCapabilitiesRequest()
            let sent = send(request.command)
            capability = sent ? request : nil
            phase = sent ? .negotiating : .unavailable
        case .negotiating:
            switch capability?.consume(lines: lines) {
            case .supported: phase = .waitingForLegacy
            case .failed: phase = .unavailable
            case nil: break
            }
        case .waitingForLegacy:
            if legacyQuiescent { phase = .ready }
        case .ready:
            return pollQueue(lines: lines, now: now, send: send)
        case .unavailable, .failed:
            break
        }
        return nil
    }

    private mutating func pollQueue(lines: [String], now: Date, send: (String) -> Bool) -> HvfOrderedInputQueue.Update {
        let before = queue.events
        let mode: HvfUnicodeInputRequest.TextMode = takes(.queuedTextDispatch)
            ? (takes(.textFallback) ? .automatic : .queued) : .plain
        let update = queue.advance(lines: lines, now: now, textMode: mode, send: send)
        switch update {
        case .sent:
            heldBeforeSent = held
            held.sent(before[0])
        case .inserted:
            held.inserted(before[0])
            heldBeforeSent = nil
        case let .cancelled(reason, _):
            if reason.permitsLegacyRetry {
                // A request that reached Windows in part would not be eligible for retry.
                notInserted += before
                if let heldBeforeSent { held = heldBeforeSent }
            } else {
                phase = .failed
            }
            heldBeforeSent = nil
            if reason == .transportFailed || reason == .expired { releaseOwed(now: now) }
        case .idle, .waiting: break
        }
        return update
    }

    mutating func takeNotInserted() -> [HvfOrderedInputQueue.Event] {
        defer { notInserted.removeAll() }
        return notInserted
    }

    /// Starts the cleanup; the next polls report its outcome.
    mutating func releaseOwed(now: Date) {
        guard !recovering, !blocked else { return }
        // Keep waiting for a release already on the wire. Only queue the others behind it.
        var remaining = held
        if let pending = cleanup.events.first { remaining.inserted(pending) }
        guard remaining.releases.allSatisfy({ cleanup.enqueue($0, now: now) }) else {
            blocked = true
            cleanup.cancel(.transportFailed)
            return
        }
        recovering = cleanup.count > 0
    }

    private mutating func pollCleanup(serviceReady: Bool, lines: [String], now: Date,
                                      send: (String) -> Bool) -> HvfOrderedInputQueue.Update {
        let first = cleanup.events.first
        let update = serviceReady ? cleanup.advance(lines: lines, now: now, send: send) : cleanup.cancel(.sessionChanged)
        if case .inserted = update, let first {
            held.inserted(first)
            recovering = cleanup.count > 0
        }
        // A release Windows inserted nothing of (a secure desktop) is still owed, and so is every release after it: the
        // router's next attempt to leave its fallback, or the next target change, retries them.
        if case let .cancelled(reason, _) = update {
            recovering = false
            if reason == .expired || reason == .transportFailed, let first {
                // This release may have reached Windows. Never repeat it, but other buttons still need their own up.
                held.inserted(first)
                phase = .failed
                releaseOwed(now: now)
            } else if reason != .notInserted { blocked = true }
        }
        return update
    }

    /// Cancels host-side ownership; cannot undo input already inserted in Windows. A host target change keeps the
    /// negotiated encodings, which describe the guest agent, and releases what is held; any other reason forgets both.
    @discardableResult
    mutating func reset(_ reason: HvfOrderedInputQueue.Failure, now: Date = Date()) -> HvfOrderedInputQueue.Update {
        heldBeforeSent = nil
        if reason == .targetChanged {
            if let pending = queue.takePendingRelease() { cleanup = pending }
            defer { releaseOwed(now: now) }
            return usesAgent || phase == .waitingForLegacy ? queue.cancel(reason) : endAgent(reason)
        }
        cleanup.cancel(reason)
        recovering = false
        held = HvfPointerHeldState()
        return endAgent(reason)
    }

    private mutating func endAgent(_ reason: HvfOrderedInputQueue.Failure) -> HvfOrderedInputQueue.Update {
        heldBeforeSent = nil
        capability = nil
        phase = .disconnected
        return queue.cancel(reason)
    }
}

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
