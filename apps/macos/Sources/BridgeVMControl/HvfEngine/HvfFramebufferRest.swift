#if canImport(AppKit)
import AppKit
import QuartzCore

extension FBLayerView {
    private var canWaitForFrame: Bool {
        guard let session, case .connected = session.connectionState else { return false }
        return display == .first && crop == nil && session.appWindows == nil && !session.isLinuxGuest
            && session.config.virtioGpu2d && !session.config.virtioGpu3d && !session.config.usesSecondDisplay
            && !session.config.gamepadEnabled && !session.mouseCaptured
            && session.pause == .running && drivesFrames
    }

    private var canRest: Bool { canWaitForFrame && !canDragOut && !windowIsKey() }

    // A cursor move or caret blink can wake us before Windows draws a key or
    // click. Watch the next few updates for 80 ms. The normal display link
    // keeps running, including its input sampling and cursor updates.
    func awaitInputFrame() {
        wakeForInput()
        if inputFrame == nil { awaitUpdates(until: CACurrentMediaTime() + 0.08, remaining: 8) }
    }

    private func awaitUpdates(until deadline: TimeInterval, remaining: Int) {
        let left = deadline - CACurrentMediaTime()
        guard left > 0, remaining > 0, canWaitForFrame, displayLinkRuns,
              let mapping = frameSource.framebufferMapping, !frameSource.frameRequester.answers(mapping),
              let wait = HvfFrameWait(mapping, shown: frameSource.lastProcessedSeq) else { return }
        inputFrame = wait
        wait.sleep(timeoutNS: UInt64(left * 1e9)) { [weak self] wait, timedOut in
            guard let self, self.inputFrame === wait else { return }
            self.inputFrame = nil
            guard !timedOut, self.displayLinkRuns, self.canWaitForFrame else { return }
            if !wait.isCurrent(self.frameSource) {
                let outcome = self.frameSource.refresh(for: self, at: CACurrentMediaTime(), target: 0)
                self.session?.appPacing.betweenTicks(outcome)
            }
            self.awaitUpdates(until: deadline, remaining: remaining - 1)
        }
    }

    func restAfterRepeatedFrames(_ tick: HvfDisplayTick, at timestamp: TimeInterval) {
        guard tick == .repeated, canRest else { repeatedSince = nil; return }
        guard let since = repeatedSince else { repeatedSince = timestamp; return }
        guard timestamp - since >= 1, let mapping = frameSource.framebufferMapping,
              !frameSource.frameRequester.answers(mapping),
              let wait = HvfFrameWait(mapping, shown: frameSource.lastProcessedSeq) else { return }
        setDisplayLinkPaused(true)
        resting = wait
        waitForFrame(wait)
    }

    private func waitForFrame(_ wait: HvfFrameWait) {
        wait.sleep { [weak self] wait, timedOut in
            guard let self, self.resting === wait else { return }
            if timedOut, self.canRest, wait.isCurrent(self.frameSource) {
                self.updateGuestCursor(pointer: self.hostPointer(), reload: true)
                self.waitForFrame(wait)
            } else {
                self.wakeForInput()
                // The first display-link tick can be a whole refresh away.
                // Present once now without counting a tick or waiting for a vsync.
                if self.displayLinkRuns {
                    let outcome = self.refreshFrame(at: CACurrentMediaTime(), target: 0)
                    self.session?.appPacing.betweenTicks(outcome)
                }
            }
        }
    }
}

/// While a non-key 2D display is still, sleep on the BVFB sequence word instead
/// of ticking at the screen's refresh rate. The mapping must outlive the wait.
/// Each wait is bounded so a cursor change, replacement writer or missing wake
/// still gets a normal display read. Only the kernel reads the word here.
final class HvfFrameWait: @unchecked Sendable {
    private let mapping: HvfFramebufferMapping
    private let shown: UInt64
    private let wait: Wait

    // <os/os_sync_wait_on_address.h> is not imported by the Darwin module.
    // The public API was added in macOS 14.4. Keep ticking when unavailable.
    private typealias Wait = @convention(c)
        (UnsafeMutableRawPointer, UInt64, Int, UInt32, UInt32, UInt64) -> CInt
    private static let systemWait: Wait? = {
        guard let program = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(program) }
        guard let symbol = dlsym(program, "os_sync_wait_on_address_with_timeout") else { return nil }
        return unsafeBitCast(symbol, to: Wait.self)
    }()

    init?(_ mapping: HvfFramebufferMapping, shown: UInt64) {
        guard let wait = Self.systemWait else { return nil }
        self.mapping = mapping
        self.shown = shown
        self.wait = wait
    }

    @MainActor
    func isCurrent(_ source: HvfFramebufferFrameSource) -> Bool {
        mapping === source.framebufferMapping && mapping.currentLength(matching: source.framebufferPath) == mapping.length
            && HvfFramebufferFrameReader.acquireSequence(mapping.pointer) == shown && !source.frameRequester.answers(mapping)
    }

    func sleep(timeoutNS: UInt64 = 120_000_000, _ done: @escaping @MainActor @Sendable (HvfFrameWait, Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let shared: UInt32 = 1, machAbsoluteTime: UInt32 = 32
            let status = wait(mapping.pointer.advanced(by: 24), shown, 8, shared, machAbsoluteTime, timeoutNS)
            let timeout = status < 0 && errno == ETIMEDOUT
            DispatchQueue.main.async { done(self, timeout) }
        }
    }
}
#endif
