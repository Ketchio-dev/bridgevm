#if canImport(AppKit)
import AppKit
import QuartzCore

extension FBLayerView {
    /// One display-link tick: show the newest frame, then count the tick in the runtime session's
    /// `app display pacing:` record (HvfAppPacingRecords.swift). Counting reads only the link's times,
    /// the tick's outcome and its duration; it changes nothing the view shows or requests. Only the ticks that read
    /// frames count (HvfFramebufferFrameSource.driver): another view's ticks fall on the same vsyncs.
    @objc func step(_ link: CADisplayLink) {
        let started = HvfAppPacingClock.now()
        let timestamp = link.timestamp, target = link.targetTimestamp
        let tick = refreshFrame(at: timestamp, target: target)
        sampleGamepad()
        if drivesFrames, display == .first {
            session?.appPacing.display(tick, timestamp: timestamp, target: target,
                                       link: ObjectIdentifier(link), work: HvfAppPacingClock.now() &- started)
        }
        // Present the retained final frame once. A new boot on this same view restarts the link.
        if session?.connectionState == .stopped { stopDisplayLink() }
        // A newly opened or uncovered window also gets the last paused frame before resting.
        else if session?.pause == .paused, tick != .busy { setDisplayLinkPaused(true) }
        else { restAfterRepeatedFrames(tick, at: timestamp) }
    }
}

extension HvfDisplayTick {
    /// A tick whose read showed nothing new.
    init(unpresented read: HvfFramebufferFrameReader.Outcome) {
        switch read {
        case .unchanged: self = .repeated
        case .invalid: self = .unmapped
        case .busy, .destinationBusy, .frame: self = .busy
        }
    }
}
#endif
