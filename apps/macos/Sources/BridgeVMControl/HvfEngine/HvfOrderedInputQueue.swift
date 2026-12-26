import Foundation

/// The ordered route's queue: one request to the agent at a time, the next one only after Windows confirmed that it
/// inserted the last. A confirmation never proves that the application used the input. A request whose outcome is
/// unknown is never sent again; its owner cancels the queue when the guest session or input target changes.
struct HvfOrderedInputQueue {
    /// Legacy delivery requires that the awaited event was unsent or that Windows inserted nothing.
    enum Failure: Equatable {
        case expired, transportFailed, sessionChanged, targetChanged, notInserted, clipboardRequired

        var permitsLegacyRetry: Bool { self == .notInserted || self == .clipboardRequired }
    }

    enum Update: Equatable {
        case idle, waiting
        case sent(UUID), inserted(UUID, draft: HvfTextDraftDelivery? = nil)
        case cancelled(Failure, discarded: Int)
    }

    private struct Entry {
        let event: Event
        let deadline: Date
    }

    static let maximumEvents = 64
    static let maximumBytes = 65_536
    private var entries: [Entry] = []
    private var active: (entry: Entry, id: UUID, request: HvfUnicodeInputRequest)?
    private(set) var byteCount = 0
    /// A control line waits right behind the newest unsent event (HvfSessionInputDriver.sendAfterInput, App Windows'
    /// WINFOCUS): nothing joins that event any more, or what is typed after the line would go in before it.
    private var tailSealed = false
    /// The one sent and awaited, then the unsent ones in order.
    var events: [Event] { ([active?.entry].compactMap { $0 } + entries).map(\.event) }
    var count: Int { entries.count + (active == nil ? 0 : 1) }

    /// A target change can drop the backlog but must keep the receipt of a release already sent.
    mutating func takePendingRelease() -> Self? {
        guard let active, active.entry.event.isRelease else { return nil }
        var pending = Self()
        pending.active = active
        pending.byteCount = active.entry.event.byteCount
        self.active = nil
        byteCount -= pending.byteCount
        return pending
    }

    mutating func sealTail() { tailSealed = true }

    /// False means the caller must surface rejection; existing input is retained.
    mutating func enqueue(_ event: Event, now: Date) -> Bool {
        guard HvfGuestInputEncoding(event) != nil else { return false }
        if active != nil, !tailSealed, let last = entries.last, let merged = last.event.absorbing(event) {
            // Behind an awaited receipt the newest unsent move, scroll or text absorbs the newer one in place
            // (Event.absorbing): no new slot, and the original deadline. A sent event is never modified.
            let others = byteCount - last.event.byteCount
            guard merged.byteCount <= Self.maximumBytes - others else { return false }
            entries[entries.count - 1] = Entry(event: merged, deadline: last.deadline)
            byteCount = others + merged.byteCount
            return true
        }
        // A release is never refused for room, or Windows would keep the key or button down: a key's comes once per
        // key held (HvfHeldKeys, at most six) and a button's once per mouse-up, so they add only a few short
        // events beyond the limits.
        guard event.isRelease || (count < Self.maximumEvents && event.byteCount <= Self.maximumBytes - byteCount)
        else { return false }
        entries.append(Entry(event: event, deadline: now.addingTimeInterval(30)))
        byteCount += event.byteCount
        tailSealed = false
        return true
    }

    /// Reads the awaited receipt from `lines`, or sends the next request.
    mutating func advance(lines: [String], now: Date, queuedTextDispatch: Bool = false, send: (String) -> Bool) -> Update {
        guard var awaited = active else { return sendNext(now: now, queuedTextDispatch: queuedTextDispatch, send: send) }
        guard now < awaited.entry.deadline else { return cancel(.expired) }
        let outcome = awaited.request.consume(lines: lines, now: now)
        active = awaited
        let event = awaited.entry.event
        switch outcome {
        case nil:
            return .waiting
        case .inserted:
            active = nil
            byteCount -= event.byteCount
            return .inserted(awaited.id, draft: event.draft)
        case .unsupported:
            guard awaited.request.queuedTextDispatch else { return cancel(.transportFailed) }
            if event.draft?.multiline == true { return cancel(.clipboardRequired) }
            // The guest positively dispatched no text: the same event goes again, with a fresh receipt ID.
            guard let plain = HvfUnicodeInputRequest(event: event, now: now) else { return cancel(.transportFailed) }
            active?.request = plain
            return send(plain.command) ? .waiting : cancel(.transportFailed)
        case .failed(.expired): return cancel(.expired)
        case .failed(.guestRejected), .failed(.invalidReceipt): return cancel(.transportFailed)
        case .failed(.notInserted): return cancel(.notInserted)
        }
    }

    private mutating func sendNext(now: Date, queuedTextDispatch: Bool, send: (String) -> Bool) -> Update {
        guard let next = entries.first else { return .idle }
        guard now < next.deadline else { return cancel(.expired) }
        // Older agents accept key packets but may lose multiline formatting in the target editor.
        if !queuedTextDispatch, next.event.draft?.multiline == true { return cancel(.clipboardRequired) }
        let id = UUID()
        guard let request = HvfUnicodeInputRequest(event: next.event, now: now, id: id, queuedTextDispatch: queuedTextDispatch)
        else { return cancel(.transportFailed) }
        active = (entries.removeFirst(), id, request)
        // Lines collected before this send cannot acknowledge this new request.
        return send(request.command) ? .sent(id) : cancel(.transportFailed)
    }

    @discardableResult
    mutating func cancel(_ reason: Failure) -> Update {
        defer { self = Self() }
        return .cancelled(reason, discarded: count)
    }
}
