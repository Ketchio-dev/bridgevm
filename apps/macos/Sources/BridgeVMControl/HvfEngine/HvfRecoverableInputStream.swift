import Foundation

/// Cleanup shares the serial agent transport but never replays a user request.
struct HvfRecoverableInputStream {
    private var stream = HvfNegotiatedInputStream()
    private var cleanup = HvfPointerCleanup()
    /// What was held before the event in flight went out; nil with none in flight.
    private var heldBeforeSent: HvfPointerHeldState?
    /// Events that did not reach Windows, in their original order (`takeNotInserted`).
    private var notInserted: [HvfOrderedInputQueue.Event] = []
    var isRecovering: Bool { cleanup.recovering && !cleanup.blocked }
    var state: HvfNegotiatedInputStream.State { cleanup.blocked ? .failed : (isRecovering ? .negotiating : stream.state) }
    var count: Int { stream.count + cleanup.count }
    /// Whether input goes to the agent now, not to the VMM.
    var usesAgent: Bool { stream.state == .ready }
    func takes(_ marker: HvfInputCapability) -> Bool { stream.takes(marker) }
    /// A press Windows inserted whose release it has not, a held key's included: a `notInserted` release leaves it
    /// held here.
    var owesRelease: Bool { !cleanup.held.releases.isEmpty }
    /// The keys sent `down:` halves may have pressed in Windows and no `up:` has released (HvfPointerHeldState).
    var heldKeys: [String] { cleanup.held.keys }

    /// A physical mouse-up can arrive before the press goes out or after a fallback dropped it.
    /// Once cleanup takes over it supplies any necessary releases itself.
    func hasPress(button: Int, verb: String) -> Bool {
        guard state == .ready else { return false }
        return cleanup.held.holds(button: button) || stream.unconfirmed.contains { event in
            guard case let .pointer(value) = event else { return false }
            return value.hasPrefix(verb + ":")
        }
    }

    /// Sends that release (HvfPointerCleanup) ahead of anything else; the next polls report its outcome.
    mutating func releaseOwed(now: Date) { cleanup.begin(now: now) }

    mutating func sealTail() { stream.sealTail() }

    mutating func enqueue(_ event: HvfOrderedInputQueue.Event, now: Date) -> HvfNegotiatedInputStream.Admission {
        guard !cleanup.blocked, !isRecovering else { return .refused }
        return stream.enqueue(event, now: now)
    }

    mutating func poll(serviceReady: Bool, legacyQuiescent: Bool, lines: [String], now: Date,
                       send: (String) -> Bool) -> HvfAcknowledgedInputStream.Update? {
        guard !cleanup.blocked else { return nil }
        if isRecovering { return cleanup.poll(serviceReady: serviceReady, lines: lines, now: now, send: send) }
        let before = stream.unconfirmed
        let update = stream.poll(serviceReady: serviceReady, legacyQuiescent: legacyQuiescent,
                                 lines: lines, now: now, send: send)
        switch update {
        case .sent:
            heldBeforeSent = cleanup.held
            cleanup.held.sent(before[0])
        case .inserted:
            cleanup.held.inserted(before[0])
            heldBeforeSent = nil
        case let .cancelled(reason, _):
            if reason.permitsLegacyRetry {
                // A request that reached Windows in part would not be eligible for retry.
                notInserted += before
                if let heldBeforeSent { cleanup.held = heldBeforeSent }
            }
            heldBeforeSent = nil
            if reason == .transportFailed || reason == .expired { cleanup.begin(now: now) }
        default: break
        }
        return update
    }

    mutating func takeNotInserted() -> [HvfOrderedInputQueue.Event] {
        defer { notInserted.removeAll() }
        return notInserted
    }

    @discardableResult
    mutating func reset(_ reason: HvfOrderedInputQueue.Failure, now: Date = Date()) -> HvfAcknowledgedInputStream.Update {
        let update = stream.reset(reason)
        heldBeforeSent = nil
        if reason == .targetChanged {
            cleanup.begin(now: now)
        } else {
            cleanup.reset(reason)
        }
        return update
    }
}
