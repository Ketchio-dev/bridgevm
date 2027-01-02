import Foundation

/// What one display-link tick of the live display did (FBLayerView.refreshFrame).
enum HvfDisplayTick: Equatable {
    /// No BVFB file was mapped, or the mapped file stopped being one the view can read.
    case unmapped
    /// The shown frame is still the newest the writer published.
    case repeated
    /// A newer frame could not be taken this tick (the writer held it past the read budget, or no
    /// memory or image), so the shown frame stayed.
    case busy
    /// A new frame went to the layer. `previous` is the sequence shown before it, UInt64.max after
    /// the mapping was (re)made; `published` is its BVFB publish time, 0 when the writer left none.
    case presented(sequence: UInt64, previous: UInt64, published: UInt64)
}

/// The live display's `app display pacing:` record for one runtime session (HvfAppPacingRecords.swift).
///
/// Each display-link tick moves fixed-size counters on the main thread; nothing is logged per frame:
/// - ticks by outcome; they always sum to `ticks`.
/// - the display's frame period (CADisplayLink targetTimestamp - timestamp) range in microseconds, and
///   skipped vsyncs estimated at the period preceding each gap, plus the longest gap. A tick whose
///   period is outside 1 ms to 1 s, which no display has, is untimed: it counts only by its outcome.
/// - each new frame's hold: the whole vsyncs since the previous new frame, 1 to 6 or longer. A frame
///   that starts a run (after a mapping change, a new link or a frame without a target vsync)
///   or is untimed has no hold or age; `first_frames` counts those.
/// - frames assigned between ticks (input and idle wakes), without a target vsync. They interrupt
///   the hold estimate, not the display-link clock. Sequence gaps count across these assignments too.
/// - each new frame's content age: from its BVFB publish time to its target vsync (not actual presentation), on the shared
///   CLOCK_UPTIME_RAW timebase; unknown when the writer left no time or it is not before that vsync.
/// - the longest tick (the app's own copy, image and layer work) and, from HvfMainThreadStalls, the main
///   run loop's busy stretches over 50 ms.
///
/// Buckets take a value at most their bound, in the unit the record prints. Counting reads only the
/// link's times and the tick's outcome; it changes nothing the view shows or asks the writer for.
struct HvfDisplayPacingRecord: Equatable {
    static let prefix = "app display pacing:"
    static let fields = [
        "ticks", "presented", "repeated", "busy", "unmapped", "first_frames", "skipped",
        "period_min_us", "period_max_us", "missed_vsyncs", "max_tick_gap_ms",
        "hold_1", "hold_2", "hold_3", "hold_4", "hold_5", "hold_6", "hold_gt_6",
        "age_le_8ms", "age_le_17ms", "age_le_33ms", "age_le_50ms", "age_le_100ms", "age_gt_100ms",
        "age_unknown", "max_age_us", "max_work_us", "stalls_gt_50ms", "max_stall_ms", "between_ticks",
    ]
    /// Upper bounds of the content-age buckets in microseconds; an older frame is age_gt_100ms.
    static let ageBounds: [UInt64] = [8_000, 17_000, 33_000, 50_000, 100_000]
    /// Holds of 1 to `longestHold` vsyncs have their own bucket; a longer one is hold_gt_6.
    static let longestHold = 6

    private(set) var ticks: UInt64 = 0, presented: UInt64 = 0, repeated: UInt64 = 0, busy: UInt64 = 0
    private(set) var unmapped: UInt64 = 0, firstFrames: UInt64 = 0, skipped: UInt64 = 0
    private(set) var periodMin: UInt64 = 0, periodMax: UInt64 = 0, missedVsyncs: UInt64 = 0, maxTickGap: UInt64 = 0
    private(set) var holds = [UInt64](repeating: 0, count: longestHold + 1)
    private(set) var ages = [UInt64](repeating: 0, count: ageBounds.count + 1)
    private(set) var ageUnknown: UInt64 = 0, maxAge: UInt64 = 0, maxWork: UInt64 = 0
    private(set) var betweenTicks: UInt64 = 0
    private var lastSequence: UInt64?
    private var link: ObjectIdentifier?
    private var lastTick: Double?, lastPresent: Double?
    private var lastPeriod: Double = 0
    private var holdVsyncs: UInt64?

    /// A covered window deliberately stopped ticking. Its next tick and frame start a new interval.
    mutating func breakContinuity() {
        lastTick = nil
        lastPresent = nil
        lastSequence = nil
    }

    private mutating func assignment(sequence: UInt64, previous: UInt64) {
        if previous == lastSequence, sequence > previous, (sequence - previous) % 2 == 0 {
            skipped &+= (sequence - previous) / 2 - 1
        }
        lastSequence = sequence
    }

    mutating func noteBetweenTicks(_ outcome: HvfDisplayTick) {
        guard case let .presented(sequence, previous, _) = outcome else { return }
        betweenTicks &+= 1
        assignment(sequence: sequence, previous: previous)
        lastPresent = nil
    }

    /// One tick of display link `link` at vsync `timestamp`, whose content shows at `target` (seconds on
    /// the CLOCK_UPTIME_RAW timebase); `work` is the tick's own duration in nanoseconds.
    mutating func note(_ tick: HvfDisplayTick, timestamp: Double, target: Double, link: ObjectIdentifier, work: UInt64) {
        ticks &+= 1
        maxWork = max(maxWork, work)
        if let prior = self.link, prior != link { breakContinuity() }
        self.link = link
        let period = target - timestamp, micros = Self.micros(period)
        let timed = timestamp.isFinite && target.isFinite && micros >= 1000 && period < 1
        if timed {
            (periodMin, periodMax) = (periodMin == 0 ? micros : min(periodMin, micros), max(periodMax, micros))
            if let lastTick, timestamp > lastTick {
                // The previous tick predicted this one. A new period describes the next interval,
                // not the gap just completed or earlier ticks in the same hold.
                let gap = timestamp - lastTick
                let elapsed = Self.vsyncs(gap, lastPeriod)
                maxTickGap = max(maxTickGap, Self.micros(gap))
                missedVsyncs &+= elapsed - 1
                holdVsyncs? &+= elapsed
            } else {
                holdVsyncs = nil
            }
            lastPeriod = period
        }
        lastTick = timed ? timestamp : nil
        switch tick {
        case .unmapped: unmapped &+= 1
        case .repeated: repeated &+= 1
        case .busy: busy &+= 1
        case let .presented(sequence, previous, published):
            presented &+= 1
            assignment(sequence: sequence, previous: previous)
            defer {
                lastPresent = timed ? timestamp : nil
                holdVsyncs = 0
            }
            guard timed, previous != .max, let lastPresent, timestamp > lastPresent else {
                firstFrames &+= 1
                return
            }
            // An untimed intervening tick broke the sum; keep the frame-to-frame estimate then.
            let hold = holdVsyncs ?? Self.vsyncs(timestamp - lastPresent, period)
            holds[Int(min(hold, UInt64(Self.longestHold + 1))) - 1] &+= 1
            noteAge(published: published, target: target)
        }
    }

    func line(stalls: HvfMainThreadSpans) -> String {
        let values = [ticks, presented, repeated, busy, unmapped, firstFrames, skipped,
                      periodMin, periodMax, missedVsyncs, maxTickGap / 1000] + holds + ages
            + [ageUnknown, maxAge, maxWork / 1000, stalls.stalls, stalls.longest / 1_000_000, betweenTicks]
        return Self.prefix + zip(Self.fields, values).map { " \($0)=\($1)" }.joined()
    }

    private mutating func noteAge(published: UInt64, target: Double) {
        let nanos = (target * 1e9).rounded(.down)
        guard published > 0, nanos.isFinite, nanos >= 0, nanos < 1.8e19, UInt64(nanos) > published else {
            ageUnknown &+= 1
            return
        }
        let age = (UInt64(nanos) - published) / 1000
        ages[Self.ageBounds.firstIndex { age <= $0 } ?? Self.ageBounds.count] &+= 1
        maxAge = max(maxAge, age)
    }

    /// Whole vsyncs in `interval` at `period`, rounded, at least 1.
    static func vsyncs(_ interval: Double, _ period: Double) -> UInt64 {
        let ratio = (interval / period).rounded()
        guard ratio.isFinite, ratio > 1 else { return 1 }
        return ratio >= 1e9 ? 1_000_000_000 : UInt64(ratio)
    }

    static func micros(_ seconds: Double) -> UInt64 {
        let value = (seconds * 1e6).rounded(.down)
        guard value.isFinite, value > 0 else { return 0 }
        return value >= 1e15 ? 1_000_000_000_000_000 : UInt64(value)
    }
}
