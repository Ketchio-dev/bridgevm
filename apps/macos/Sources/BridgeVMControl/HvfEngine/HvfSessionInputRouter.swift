import Foundation

/// The two ways input reaches Windows, and the rule for which one takes it. This is the one description of both.
///
/// - The basic route: lines in input.ctl, which the VMM turns into USB keyboard and mouse reports. It works from power-on,
///   at the sign-in screen and on a UAC prompt, but types ASCII only (other text is pasted through the clipboard,
///   HvfLegacyPaste.swift) and nothing confirms it. Code calls it `legacy`.
/// - The ordered route: requests to Guest Tools in agent.ctl, one at a time, each confirmed before the next
///   (HvfNegotiatedInputStream, HvfOrderedInputQueue). It types any text, but reaches only the signed-in desktop.
///
/// They are separate queues in Windows, so input changes route only when nothing written on the old one can still be
/// ahead: the VMM has taken every input.ctl line and a second has passed (HvfLegacyInputActivity).
///
/// - A boot this app started begins on the basic route and goes over (`activated`) once Guest Tools has said what it takes.
///   An attached VM stays on the basic route.
/// - Windows inserted nothing of a request (a sign-in, lock or UAC screen): it and all behind it go to input.ctl in order
///   (`takeLegacyReplay`), and so does later input until input.ctl is quiet (`fallback`).
/// - A request nobody confirmed may still run: it and all behind it are dropped, never sent again, and input stays basic
///   until Guest Tools restarts or Windows resets (`requestFailed`, `beginNextGeneration`).
/// - Ctrl+Alt+Delete always takes the VMM's keyboard, after the ordered input before it and before the input after it.
/// - A held key or button goes up on the route it went down.
struct HvfSessionInputRouter {
    private(set) var binding: [String]?
    private(set) var eligible = false
    private(set) var activated = false
    /// An activated router writing input to input.ctl; the ordered queue is empty whenever this is set. The only
    /// failure it outlasts is `requestFailed` (`fail` clears it).
    private(set) var fallback = false
    private(set) var failure: HvfSessionInputFailure? // see `endsAtGuestReset` for re-arming
    var failed: Bool { failure != nil }
    private var stream = HvfNegotiatedInputStream()
    private var legacy = HvfLegacyInputActivity()
    private var replay: [HvfOrderedInputQueue.Event] = []
    private var barrier: String?
    /// Ctrl+Alt+Delete routed behind ordered input still going in, and input routed after it; then, once that input
    /// has gone in or failed, the same events for input.ctl.
    private var held: [HvfOrderedInputQueue.Event] = [], heldOut: [HvfOrderedInputQueue.Event] = []
    var state: HvfNegotiatedInputStream.State { failed ? .failed : stream.state }
    var count: Int { stream.count + held.count }
    /// Whether the agent takes this extension now. The VMM's HID path has none of them, and on a secure desktop
    /// (`fallback`) the agent sees only the user desktop.
    func takes(_ marker: HvfInputCapability) -> Bool { eligible && !fallback && stream.takes(marker) }
    /// Whether a generic chord (HvfModifierChord) can reach the guest now: on the legacy route the VMM
    /// shipped with this app builds it; on the ordered route only an agent with the marker does.
    var modifierChords: Bool { onHID || stream.takes(.modifierChords) }
    /// Whether a key can be held from its press to its release now, likewise. Never behind a Ctrl+Alt+Delete: input
    /// there reaches input.ctl later, after its release could have gone.
    var keyHold: Bool { held.isEmpty && (!failed || fallback) && (onHID || stream.takes(.keyHold)) }
    private var onHID: Bool { !eligible || fallback || !stream.usesAgent }
    /// The keys input.ctl holds down (HvfLegacyInputActivity): their release goes there too.
    var legacyHeldKeys: [String] { legacy.keys }
    var legacyHeldButtons: Int { legacy.buttons }

    /// Middle, Back and Forward have no HID route. Never send a standalone up after fallback.
    func hasAgentPress(button: Int, verb: String) -> Bool {
        eligible && !fallback && held.isEmpty && stream.hasPress(button: button, verb: verb)
    }

    mutating func beginOwnedBoot(binding: [String]) {
        self = Self()
        self.binding = binding
        eligible = true
    }

    /// A guest reset's next generation: a fresh owned boot, but what input.ctl still owes carries over (the VMM's
    /// queue survives an in-process reboot; HvfLegacyInputActivity.observe ends it at a process recreation).
    mutating func beginNextOwnedBoot(binding: [String]) {
        let legacy = self.legacy
        beginOwnedBoot(binding: binding)
        self.legacy = legacy
    }

    mutating func attachUnknown(binding: [String]) {
        self = Self()
        self.binding = binding
    }

    /// Nothing routed after now joins an event routed before (HvfOrderedInputQueue.sealTail).
    mutating func sealTail() { stream.sealTail() }

    mutating func route(_ event: HvfOrderedInputQueue.Event, binding: [String], now: Date) -> HvfNegotiatedInputStream.Admission {
        guard matches(binding) else { return .refused }
        var secureAttention = false
        if case let .key(key) = event { secureAttention = HvfGuestInputEncoding.isSecureAttention(key) }
        if !held.isEmpty || (secureAttention && activated && !failed && !fallback && stream.count > 0) {
            if event.isPointerMove, held.last?.isPointerMove == true { held.removeLast() } // a newer move supersedes it
            guard held.count < HvfOrderedInputQueue.maximumEvents else { return .refused }
            held.append(event)
            return .queued
        }
        if secureAttention { return .legacy }
        guard !failed || fallback else { return .refused }
        guard eligible, !fallback else { return .legacy }
        let admission = stream.enqueue(event, now: now)
        return admission == .legacy && activated ? .refused : admission
    }

    /// A held key goes up where it went down: `.legacy` while input.ctl holds it (whatever the state), `.queued` behind
    /// its press on an ordered route taking input (even a full queue takes it), and `.refused` when neither has anything
    /// to send now (a press the ordered route still owes a release for goes up through its cleanup: leaving a
    /// fallback, a request failure or the next target change).
    mutating func routeKeyUp(_ action: String, binding: [String], now: Date) -> HvfNegotiatedInputStream.Admission {
        guard matches(binding) else { return .refused }
        if legacy.keys.contains(action) { return .legacy }
        guard eligible, activated, !failed, !fallback, held.isEmpty, stream.state == .ready else { return .refused }
        return stream.enqueue(.key(HvfModifierChord.up + action), now: now)
    }

    /// Admission is separate from recording: a failed write never gets a VMM receipt.
    mutating func admitsLegacyWrite(_ line: String, binding: [String]) -> Bool {
        guard matches(binding) else { return false }
        let secureAttention = line.hasPrefix("KEY ") && HvfGuestInputEncoding.isSecureAttention(String(line.dropFirst(4)))
        // A key the VMM holds always goes up there, even once the router failed: nothing else would release it.
        let release = line.hasPrefix("KEY " + HvfModifierChord.up)
            && legacy.keys.contains(HvfModifierChord.heldAction(String(line.dropFirst(4))) ?? "")
        return secureAttention || release || fallback || (!failed && !activated)
    }

    mutating func recordLegacyWrite(_ line: String, now: Date) {
        // Input after the chord follows it on input.ctl (Windows may switch desktops only once the VMM's keyboard
        // queue moves), until the VMM has taken it and input.ctl is quiet.
        if activated, !failed, stream.count == 0, stream.state == .ready,
           line.hasPrefix("KEY "), HvfGuestInputEncoding.isSecureAttention(String(line.dropFirst(4))) { fallback = true }
        legacy.wrote(line, now: now)
    }

    /// `legacyPending`: a legacy clipboard paste still has its `KEY ctrl+v` to write, so input.ctl is not quiet.
    mutating func poll(binding: [String], serviceReady: Bool, lines: [String], now: Date, legacyPending: Bool = false,
                       send: (String) -> Bool) -> HvfOrderedInputQueue.Update? {
        legacy.observe(lines, now: now)
        let quiet = !legacyPending && legacy.quiescent(now: now)
        // An ordered press Windows inserted may still be held (its release inserted nothing, and the HID re-send
        // cannot release a SendInput press): leaving the fallback sends that release first, the HID route stays
        // until Windows inserted it, and one that inserts nothing again is retried after the next quiet second, a
        // request failure's cleanup release included (that fallback lasts until a re-arm).
        if fallback, !failed || failure == .requestFailed, quiet, !stream.isRecovering, stream.owesRelease {
            stream.releaseOwed(now: now)
        }
        guard matches(binding), eligible, !failed || (failure == .requestFailed && stream.isRecovering) else { return nil }
        let reset = lines.contains { HvfGuestResetRecord.matches($0) }
        if activated, let reason = HvfSessionInputFailure(reset: reset, serviceReady: serviceReady, lines: lines) {
            // Windows keeps a key the old agent instance pressed down (SendInput's key state is not per process), and
            // the new instance knows nothing of it: its release goes to the new instance now, ahead of the next
            // INPUTCAPS. Nothing waits for its receipt (an id no later request takes); one that inserts nothing is lost.
            if reason == .agentRestarted {
                for key in stream.heldKeys {
                    if let request = HvfUnicodeInputRequest(event: .key(HvfModifierChord.up + key), now: now) { _ = send(request.command) }
                }
            }
            return fail(reason)
        }
        var update = stream.poll(serviceReady: serviceReady, legacyQuiescent: quiet,
                                 lines: lines, now: now, send: send)
        if fallback, !failed, quiet, !stream.isRecovering, !stream.owesRelease { fallback = false }
        if stream.state == .ready { activated = true }
        if case let .cancelled(reason, _) = update, activated {
            if reason.permitsLegacyRetry {
                // Not discarded: the caller writes them to input.ctl (takeLegacyReplay).
                replay += stream.takeNotInserted()
                legacy.restart(now: now)
                update = .cancelled(reason, discarded: 0)
            } else {
                // Discarded, never re-sent: the request may still run. Later input takes input.ctl until the failure
                // ends, so a late request can land after it, but nothing types twice.
                failure = .requestFailed
            }
            fallback = true
        }
        // A boot that never activated stays owned and legacy: the stream asks the next agent instance again.
        if stream.state == .unavailable, activated { failure = .unavailable }
        // The ordered input ahead of the chord has gone in or was handed back, or a request failed: then the chord
        // waits for nothing more, the cleanup's release that failure started included.
        if !held.isEmpty, stream.count == 0 || failure == .requestFailed {
            if activated, !failed, stream.state == .ready { fallback = true; legacy.restart(now: now) }
            heldOut += held
            held.removeAll()
        }
        // A switch that waits on input.ctl after a move gets the move's barrier line (HvfLegacyInputActivity.barrier).
        let waiting = eligible && !failed && (fallback || stream.state == .waitingForLegacy)
        barrier = waiting && !legacyPending ? legacy.barrier(now: now) : nil
        return update
    }

    /// The line to write to input.ctl now, through the session's legacy write path like any other.
    mutating func takeLegacyBarrier() -> String? {
        defer { barrier = nil }
        return barrier
    }

    /// Ctrl+Alt+Delete and the input routed after it, once the ordered input ahead of it has gone in or failed: for
    /// input.ctl in this order, after any `takeLegacyReplay`, before any later input.
    mutating func takeSecureAttention() -> [HvfOrderedInputQueue.Event] {
        defer { heldOut.removeAll() }
        return heldOut
    }

    /// The events of the last fallback, for input.ctl in this order before any later input.
    mutating func takeLegacyReplay() -> [HvfOrderedInputQueue.Event] {
        defer { replay.removeAll() }
        return replay
    }

    /// Send only cleanup during Pause. Polling the entire router could start negotiation,
    /// release deferred window commands or write a HID barrier inside the pause write.
    mutating func sendPendingRelease(now: Date, send: (String) -> Bool) -> HvfOrderedInputQueue.Update? {
        guard stream.isRecovering else { return nil }
        let update = stream.poll(serviceReady: true, legacyQuiescent: false, lines: [], now: now, send: send)
        if case .cancelled = update {
            failure = .requestFailed
            fallback = true
        }
        return update
    }

    /// A changed target discards what waits for the old one: the stream's queue, and input held behind a
    /// Ctrl+Alt+Delete, which must never reach the guest later.
    mutating func cancelTarget(now: Date = Date()) -> HvfOrderedInputQueue.Update {
        let dropped = held.count + heldOut.count
        held.removeAll(); heldOut.removeAll()
        let update = stream.reset(.targetChanged, now: now)
        guard dropped > 0 else { return update }
        if case let .cancelled(reason, discarded) = update { return .cancelled(reason, discarded: discarded + dropped) }
        return .cancelled(.targetChanged, discarded: dropped)
    }

    private mutating func matches(_ next: [String]) -> Bool {
        guard binding == nil || binding == next else {
            _ = fail(.bindingChanged)
            return false
        }
        return true
    }

    private mutating func fail(_ reason: HvfSessionInputFailure) -> HvfOrderedInputQueue.Update {
        failure = reason
        eligible = false
        fallback = false
        replay.removeAll()
        barrier = nil
        let dropped = held.count
        held.removeAll(); heldOut.removeAll()
        let update = stream.reset(.sessionChanged)
        guard dropped > 0, case let .cancelled(reason, discarded) = update else { return update }
        return .cancelled(reason, discarded: discarded + dropped)
    }
}

/// Why an activated router stopped routing. A guest reset record replaces the harness, which tails
/// agent.ctl from its own start, so nothing queued for the old agent can reach the next one. Failures
/// of the old agent, its service or its requests therefore end at a reset record, even a later one.
/// An agent restart within the same harness ends the old agent instance's failures too (`endsAtAgentRestart`).
/// A changed binding is another VM identity and stays failed until a new owned boot.
enum HvfSessionInputFailure: Equatable {
    case guestReset
    case bindingChanged
    /// READY, re-READY or SERVICE start without a reset record; re-armed in the same batch.
    case agentRestarted
    case serviceLost
    /// Transport failure, expiry, guest rejection or an invalid receipt; the request may still run. Until it ends,
    /// input takes input.ctl (the router's `fallback`: basic keyboard and mouse).
    case requestFailed
    case unavailable

    /// The reason the activated generation ends in this batch, or nil while it continues.
    init?(reset: Bool, serviceReady: Bool, lines: [String]) {
        if reset { self = .guestReset; return }
        if lines.contains(where: Self.isAgentRestart) { self = .agentRestarted; return }
        guard !serviceReady else { return nil }
        self = .serviceLost
    }

    /// A new agent instance in the same harness: crashed and restarted, or updated within the boot.
    static func isAgentRestart(_ line: String) -> Bool {
        line.hasPrefix("BVAGENT READY") || line.hasPrefix("BVAGENT re-READY") || line.hasPrefix("BVAGENT SERVICE start")
    }

    /// An agent restart or a guest reset: nothing sent to the old instance gets a receipt any more.
    static func endsAgentInstance(_ line: String) -> Bool { isAgentRestart(line) || HvfGuestResetRecord.matches(line) }

    var endsAtGuestReset: Bool {
        switch self {
        case .guestReset, .agentRestarted, .serviceLost, .requestFailed: return true
        case .bindingChanged, .unavailable: return false
        }
    }

    /// What failed with the old agent instance, its capabilities included, ends with it. Its requests are never sent
    /// again: the harness (agent_restart.rs) drops the one on the wire, and one it still queues reaches the new agent
    /// ahead of the next INPUTCAPS, so no later ordered request overtakes it; its receipt then names an old id. A lost
    /// service is the host's (a Stop), not the agent's.
    var endsAtAgentRestart: Bool {
        switch self {
        case .agentRestarted, .requestFailed, .unavailable: return true
        case .guestReset, .bindingChanged, .serviceLost: return false
        }
    }
}

extension HvfSessionInputRouter {
    /// The owner's poll of one run.log batch. `poll` first cancels the generation a reset record or an
    /// agent restart in this batch ends; a failed router may retain only its bounded pointer cleanup.
    mutating func pollBatch(binding: [String], serviceReady: Bool, lines: [String], now: Date, legacyPending: Bool = false,
                            send: (String) -> Bool) -> HvfOrderedInputQueue.Update? {
        let update = poll(binding: binding, serviceReady: serviceReady, lines: lines, now: now,
                          legacyPending: legacyPending, send: send)
        beginNextGeneration(binding: binding, lines: lines)
        return update
    }

    /// Re-arms a failed router when `lines` end its failure (a guest reset record, or an agent restart within the
    /// harness), for the same binding only, as a fresh owned boot (what input.ctl still owes carries over): legacy
    /// input until the new agent's own INPUTCAPS handshake and a quiet HID route, the handshake sent on a later poll
    /// with the service started. No old request is replayed, and a release the old agent instance's press still owes
    /// is dropped: the agent keeps no input state across a restart (a button the old instance pressed can stay down
    /// in Windows until the next click).
    /// Only an activated owned boot fails for such a reason, so attached or legacy routers never re-arm.
    mutating func beginNextGeneration(binding next: [String], lines: [String]) {
        guard let failure, binding == next else { return }
        let reset = failure.endsAtGuestReset && lines.contains { HvfGuestResetRecord.matches($0) }
        let restart = failure.endsAtAgentRestart && lines.contains(where: HvfSessionInputFailure.isAgentRestart)
        guard reset || restart else { return }
        beginNextOwnedBoot(binding: next)
    }
}

extension HvfSessionInputRouter {
    /// Names why a display press did not take the ordered path, in the characters the T17 display
    /// diagnostic keeps (letters, digits, '-', '=', space): whether the router was owned, how far
    /// negotiation got and whether the session was an attachment.
    func routeDiagnostic(attached: Bool) -> String {
        [eligible ? "owned" : "unowned", "\(state)", activated ? "active" : "inactive", fallback ? "fallback" : nil,
         failed ? "failed" : nil, attached ? "attached" : nil].compactMap { $0 }.joined(separator: "-")
    }
}
