#if canImport(AppKit)
import AppKit
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfFramebufferBindingTests: XCTestCase {
    func testSessionReplacementClearsOldFrameButSameSessionDoesNot() throws {
        let first = makeSession(), second = makeSession()
        let view = FBLayerView(session: first)
        defer { view.teardown() }
        let layer = try XCTUnwrap(view.layer)
        let provider = try XCTUnwrap(CGDataProvider(data: Data([0, 0, 0, 255]) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        layer.contents = image
        view.updateSession(first)
        XCTAssertTrue(view.session === first)
        XCTAssertNotNil(layer.contents)
        view.updateSession(second)
        XCTAssertTrue(view.session === second)
        XCTAssertNil(layer.contents)
    }

    func testViewDoesNotKeepSessionAlive() throws {
        var session: HvfEngineSession? = makeSession()
        let observed = WeakReference(session)
        let view = FBLayerView(session: try XCTUnwrap(session))
        defer { view.teardown() }
        session = nil
        XCTAssertNil(observed.object)
        XCTAssertNil(view.session)
    }

    func testStillBackgroundDisplayWakesForTheFirstMoveAndNeverRestsWhileKey() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Shared frame wait needs macOS 14.4") }
        final class Window: NSWindow {
            override var occlusionState: NSWindow.OcclusionState { [.visible] }
        }
        try HvfFramebufferAvailabilityFixture.run { fixture, session, view, path in
            session.config.virtioGpu2d = true
            session.config.virtioGpu3d = false
            let window = Window(contentRect: view.bounds, styleMask: [], backing: .buffered, defer: true)
            window.contentView = view
            defer { window.contentView = nil }
            let link = try XCTUnwrap(view.frameDisplayLink)
            view.windowIsKey = { false }
            view.restAfterRepeatedFrames(.repeated, at: 0)
            view.restAfterRepeatedFrames(.repeated, at: 2)
            XCTAssertTrue(link.isPaused)
            let waiting = try XCTUnwrap(view.resting)
            XCTAssertTrue(waiting.isCurrent(view.frameSource))
            let before = try fixture.commands()
            view.mouseMoved(with: try HvfFramebufferAvailabilityFixture.mouse(.mouseMoved))
            XCTAssertFalse(link.isPaused)
            XCTAssertNil(view.resting)
            view.step(link)
            XCTAssertNotEqual(try fixture.commands(), before)
            try HvfFramebufferAvailabilityFixture.update(UInt64(4), offset: 24, path: path)
            XCTAssertFalse(waiting.isCurrent(view.frameSource))
            view.step(link)
            XCTAssertEqual(view.frameSource.lastProcessedSeq, 4)

            view.windowIsKey = { true }
            view.restAfterRepeatedFrames(.repeated, at: 3)
            view.restAfterRepeatedFrames(.repeated, at: 5)
            XCTAssertFalse(link.isPaused)
        }
    }

    func testInputWakeAssignsAFrameWithoutInventingADisplayTick() throws {
        final class Window: NSWindow {
            override var occlusionState: NSWindow.OcclusionState { [.visible] }
        }
        try HvfFramebufferAvailabilityFixture.run { _, session, view, path in
            session.config.virtioGpu2d = true
            session.config.virtioGpu3d = false
            let window = Window(contentRect: view.bounds, styleMask: [], backing: .buffered, defer: true)
            window.contentView = view
            defer { window.contentView = nil }
            // Only the wait callback can advance the layer. A new sequence before sleep
            // makes the kernel return immediately, without needing the writer's wake.
            let link = try XCTUnwrap(view.frameDisplayLink)
            link.remove(from: .main, forMode: .common)
            session.appPacing.begin()
            defer { _ = session.appPacing.end(evidenceDir: "") }
            let id = ObjectIdentifier(link)
            session.appPacing.display(.presented(sequence: 2, previous: .max, published: 0),
                                      timestamp: 1, target: 1.016, link: id, work: 0)
            let old = try HvfFramebufferAvailabilityFixture.contents(view)
            try HvfFramebufferAvailabilityFixture.update(UInt64(6), offset: 24, path: path)
            view.awaitInputFrame()
            XCTAssertNotNil(view.inputFrame)
            let deadline = Date().addingTimeInterval(2)
            while view.frameSource.lastProcessedSeq != 6, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            XCTAssertEqual(view.frameSource.lastProcessedSeq, 6)
            XCTAssertFalse(try HvfFramebufferAvailabilityFixture.contents(view) === old)
            XCTAssertEqual(view.refreshFrame(at: 1.016), .repeated)
            session.appPacing.display(.presented(sequence: 8, previous: 6, published: 0),
                                      timestamp: 1.032, target: 1.048, link: id, work: 0)
            let record = session.appPacing.display
            XCTAssertEqual(record.ticks, 2)
            XCTAssertEqual(record.skipped, 1, "sequence 4 never reached the layer")
            XCTAssertEqual(record.holds.reduce(0, +), 0, "sequence 2 did not stay on the layer for both ticks")
            XCTAssertTrue(session.appPacing.lines[0].contains(" between_ticks=1"))
        }
    }

    func testRapidEditsShareOneFrameWaitAndCoveringTheWindowCancelsIt() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Shared frame wait needs macOS 14.4") }
        final class Window: NSWindow {
            override var occlusionState: NSWindow.OcclusionState { [.visible] }
        }
        try HvfFramebufferAvailabilityFixture.run { _, session, view, _ in
            session.config.virtioGpu2d = true
            session.config.virtioGpu3d = false
            let window = Window(contentRect: view.bounds, styleMask: [], backing: .buffered, defer: true)
            window.contentView = view
            defer { window.contentView = nil }
            XCTAssertTrue(view.sendGuestText("a"))
            let wait = try XCTUnwrap(view.inputFrame)
            XCTAssertTrue(view.sendGuestText("b"))
            XCTAssertTrue(view.inputFrame === wait)
            XCTAssertTrue(view.displayLinkRuns)

            view.setDisplayLinkPaused(true)
            XCTAssertNil(view.inputFrame)
            XCTAssertTrue(view.sendGuestText("c"))
            XCTAssertNil(view.inputFrame)
            XCTAssertFalse(view.displayLinkRuns)
        }
    }

    func testPausedWindowTakesOneFinalFrameAndResumesOnTheSameLink() throws {
        final class Window: NSWindow {
            override var occlusionState: NSWindow.OcclusionState { [.visible] }
        }
        try HvfFramebufferAvailabilityFixture.run { fixture, session, view, path in
            let window = Window(contentRect: view.bounds, styleMask: [], backing: .buffered, defer: true)
            window.contentView = view
            defer { window.contentView = nil }
            let link = try XCTUnwrap(view.frameDisplayLink)
            session.pauseReported("BVPAUSE paused")
            try HvfFramebufferAvailabilityFixture.update(UInt64(4), offset: 24, path: path)
            view.step(link)
            XCTAssertTrue(link.isPaused)
            XCTAssertEqual(view.frameSource.lastProcessedSeq, 4)
            XCTAssertNotNil(view.layer?.contents)

            let before = try fixture.commands()
            view.mouseMoved(with: try HvfFramebufferAvailabilityFixture.mouse(.mouseMoved))
            session.pauseReported("BVPAUSE resumed paused_ms=500 vtimer_offset=0x2b")
            XCTAssertTrue(view.frameDisplayLink === link)
            XCTAssertFalse(link.isPaused)
            try HvfFramebufferAvailabilityFixture.update(UInt64(6), offset: 24, path: path)
            view.step(link)
            XCTAssertEqual(view.frameSource.lastProcessedSeq, 6)
            XCTAssertEqual(try fixture.commands(), before, "A pointer move from the paused window must not play on resume")

            // Pause and Resume may finish between two display ticks. Even in a running
            // display link, a move offered while Resume is pending must not move the guest.
            session.pauseReported("BVPAUSE paused")
            session.pause = .resuming(sentAt: session.ownedStartNow())
            view.mouseMoved(with: try HvfFramebufferAvailabilityFixture.mouse(.mouseMoved))
            session.pauseReported("BVPAUSE resumed paused_ms=2 vtimer_offset=0x2c")
            view.step(link)
            XCTAssertEqual(try fixture.commands(), before)
        }
    }

    func testStoppedWindowKeepsFinalFrameAndRestartsOnNextBoot() throws {
        try HvfFramebufferAvailabilityFixture.run { _, session, view, path in
            let window = NSWindow(contentRect: view.bounds, styleMask: [], backing: .buffered, defer: true)
            window.contentView = view
            defer { window.contentView = nil }

            try HvfFramebufferAvailabilityFixture.writeFrame(path, sequence: 4)
            session.connectionState = .stopped
            view.updateSession(session)
            view.step(try XCTUnwrap(view.frameDisplayLink))
            XCTAssertEqual(view.frameSource.lastProcessedSeq, 4)
            XCTAssertNil(view.frameDisplayLink)
            view.updateSession(session)
            XCTAssertNil(view.frameDisplayLink)

            session.connectionState = .booting
            view.updateSession(session)
            try HvfFramebufferAvailabilityFixture.writeFrame(path, sequence: 6)
            view.step(try XCTUnwrap(view.frameDisplayLink))
            XCTAssertEqual(view.frameSource.lastProcessedSeq, 6)
            XCTAssertNotNil(view.frameDisplayLink)
        }
    }

    /// A hidden window reports no size, so one that comes back (minimised, then restored on another screen)
    /// sends the size it has now.
    func testARevealedWindowSendsItsSize() throws {
        final class Window: NSWindow {
            var shown = false
            override var isVisible: Bool { shown }
            override var occlusionState: NSWindow.OcclusionState { shown ? [.visible] : [] }
        }

        try HvfFramebufferAvailabilityFixture.run { fixture, _, view, _ in
            let window = Window(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                                styleMask: [], backing: .buffered, defer: true)
            window.contentView = view
            defer { window.contentView = nil }
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            let resize = { String(decoding: (try? fixture.bytes(fixture.input)) ?? Data(), as: UTF8.self)
                .split(separator: "\n").filter { $0.hasPrefix("RESIZE ") } }
            XCTAssertEqual(resize(), [], "hidden: no size")
            window.shown = true
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            XCTAssertEqual(resize(), ["RESIZE 800x600"])
            window.shown = false
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            window.shown = true
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            XCTAssertEqual(resize(), ["RESIZE 800x600"], "the same size again is not sent twice")
        }
    }

    func testOcclusionPausesTheLinkAndRevealResumesTheSameDisplay() throws {
        final class Window: NSWindow {
            var showsContent = true
            var shared = false
            override var hasActiveWindowSharingSession: Bool { shared }
            override var occlusionState: NSWindow.OcclusionState { showsContent ? [.visible] : [] }
        }

        try HvfFramebufferAvailabilityFixture.run { fixture, session, view, _ in
            let window = Window(contentRect: view.bounds,
                                styleMask: [], backing: .buffered, defer: true)
            window.contentView = view
            defer { window.contentView = nil }
            let link = try XCTUnwrap(view.frameDisplayLink)
            XCTAssertFalse(link.isPaused)
            session.appPacing.begin()
            defer { _ = session.appPacing.end(evidenceDir: "") }
            let id = ObjectIdentifier(link)
            session.appPacing.display(.presented(sequence: 2, previous: .max, published: 0),
                                      timestamp: 1, target: 1.016, link: id, work: 0)

            let before = try fixture.commands()
            view.mouseMoved(with: try HvfFramebufferAvailabilityFixture.mouse(.mouseMoved))
            window.showsContent = false
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            XCTAssertTrue(link.isPaused)
            view.mouseMoved(with: try HvfFramebufferAvailabilityFixture.mouse(.mouseMoved))
            window.showsContent = true
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            XCTAssertFalse(link.isPaused)
            XCTAssertTrue(link === view.frameDisplayLink)
            session.appPacing.display(.presented(sequence: 8, previous: 2, published: 0),
                                      timestamp: 11, target: 11.016, link: id, work: 0)
            XCTAssertEqual(session.appPacing.display.missedVsyncs, 0)
            XCTAssertEqual(session.appPacing.display.firstFrames, 2)
            XCTAssertEqual(session.appPacing.display.skipped, 0)

            view.refreshFrame(at: 11)
            XCTAssertEqual(try fixture.commands(), before, "A stale pointer position must not replay on reveal")
            view.mouseMoved(with: try HvfFramebufferAvailabilityFixture.mouse(.mouseMoved))
            view.refreshFrame(at: 12)
            XCTAssertEqual(try fixture.commands().count, before.count + 1)

            window.shared = true
            window.showsContent = false
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            XCTAssertFalse(link.isPaused, "A covered window stays live for its active sharing session")
        }
    }

    private func makeSession() -> HvfEngineSession {
        let root = URL(fileURLWithPath: "/tmp/bridgevm-binding-" + UUID().uuidString)
        let config = HvfEngineConfig(
            targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true,
            shareHostDir: nil, shareGuestDir: nil, virtioNet: true, virtioGpu3d: false,
            nvmeBufferedIO: true, ctlFilePath: root.appendingPathComponent("agent.ctl").path)
        return HvfEngineSession(config: config, repoRoot: root) { _ in true }
    }
}
#endif
