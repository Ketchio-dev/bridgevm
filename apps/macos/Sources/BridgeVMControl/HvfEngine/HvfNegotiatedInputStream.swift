import Foundation

/// The owner must prove legacy input is drained before enabling this stream (`legacyQuiescent`); once ready, the
/// owner keeps the two routes apart itself (HvfSessionInputRouter).
struct HvfNegotiatedInputStream {
    /// A failed send or rejected INPUTCAPS response leaves the stream unavailable until the next agent instance.
    enum State: Equatable {
        case disconnected, negotiating, waitingForLegacy, ready, unavailable, failed
    }
    enum Admission: Equatable { case queued, legacy, refused }
    private(set) var state = State.disconnected
    private var capability: HvfInputCapabilitiesRequest?
    private var stream = HvfAcknowledgedInputStream()
    var count: Int { stream.count }
    /// A stream that is not ready leaves its input to the VMM, which takes none of the agent's extensions.
    func takes(_ marker: HvfInputCapability) -> Bool { state == .ready && capability?.takes(marker) == true }
    /// The events not confirmed yet, the one in flight first.
    var unconfirmed: [HvfOrderedInputQueue.Event] { stream.unconfirmed }

    mutating func sealTail() { stream.sealTail() }

    mutating func enqueue(_ event: HvfOrderedInputQueue.Event, now: Date) -> Admission {
        switch state {
        case .ready: return capability?.supports(event) == true && stream.enqueue(event, now: now) ? .queued : .refused
        case .failed: return .refused
        case .disconnected, .negotiating, .waitingForLegacy, .unavailable: return .legacy
        }
    }

    mutating func poll(serviceReady: Bool, legacyQuiescent: Bool, lines: [String],
                       now: Date, send: (String) -> Bool) -> HvfAcknowledgedInputStream.Update? {
        if !serviceReady {
            return state == .disconnected ? nil : reset(.sessionChanged)
        }
        // Checked for the whole batch before any receipt in it: neither the handshake nor an input request
        // outlives the agent instance it was sent to.
        if lines.contains(where: HvfSessionInputFailure.endsAgentInstance) { return reset(.sessionChanged) }
        switch state {
        case .disconnected:
            // Early guest services can delay the read-only query. Keep serving legacy input while waiting.
            let request = HvfInputCapabilitiesRequest()
            capability = request
            if send(request.command) {
                state = .negotiating
            } else {
                capability = nil; state = .unavailable
            }
        case .negotiating:
            guard var request = capability else { state = .failed; return nil }
            guard let result = request.consume(lines: lines) else {
                capability = request
                return nil
            }
            capability = request
            switch result {
            case .supported: state = .waitingForLegacy
            case .failed: state = .unavailable
            }
        case .waitingForLegacy:
            if legacyQuiescent { state = .ready }
        case .ready:
            let update = stream.advance(lines: lines, now: now, queuedTextDispatch: takes(.queuedTextDispatch), send: send)
            if case let .cancelled(reason, _) = update, !reason.permitsLegacyRetry { state = .failed }
            return update
        case .unavailable, .failed:
            break
        }
        return nil
    }

    /// Cancels host-side ownership; cannot undo input already inserted in Windows. A host
    /// target change keeps the negotiated encodings, which describe the guest agent.
    @discardableResult
    mutating func reset(_ reason: HvfOrderedInputQueue.Failure) -> HvfAcknowledgedInputStream.Update {
        if reason == .targetChanged, state == .ready || state == .waitingForLegacy { return stream.cancel(reason) }
        capability = nil; state = .disconnected
        return stream.cancel(reason)
    }
}
