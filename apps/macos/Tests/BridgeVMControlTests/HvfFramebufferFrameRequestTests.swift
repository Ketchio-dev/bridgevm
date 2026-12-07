#if canImport(AppKit)
import AppKit
import QuartzCore
import XCTest
@testable import BridgeVMControl

/// The display tick asks a writer that answers requests for a frame and leaves any other writer's file alone.
@MainActor
final class HvfFramebufferFrameRequestTests: XCTestCase {
    func testIdleDisplayTicksContinueToOfferRequests() async throws {
        try await withView(marker: 0x5145_5242) { view, path, original in
            view.refreshFrame(at: 0)
            XCTAssertNotNil(view.layer?.contents, "the published frame is still taken")
            let first = try await Self.nextRequest(path, after: 0)
            XCTAssertGreaterThan(first, 0, "the tick asked the writer for a frame")
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            XCTAssertGreaterThanOrEqual(now, first, "stamped with CLOCK_UPTIME_RAW")
            XCTAssertLessThan(now &- first, 10_000_000_000, "stamped with CLOCK_UPTIME_RAW")
            view.refreshFrame(at: 1)
            _ = try await Self.nextRequest(path, after: first)
            var written = try Data(contentsOf: path)
            written.replaceSubrange(32..<40, with: Data(count: 8))
            XCTAssertEqual(written, original, "only the request word is written")
        }
    }

    func testPauseTransitionsReadAvailableFramesWithoutWaitingOrRearmingTheHeuristic() async throws {
        // .running exercises the gap between the probe's disk-full warning and its paused acknowledgment.
        for pause: HvfPauseState in [.pausing(sentAt: 1), .paused, .resuming(sentAt: 2), .running] {
            try await withView(marker: 0x5145_5242) { view, path, _ in
                let session = try XCTUnwrap(view.session)
                view.frameSource.frameRequester.clock = { 1 }
                view.refreshFrame(at: 0)
                let first = try await Self.nextRequest(path, after: 0)
                XCTAssertEqual(first, 1)
                XCTAssertTrue(view.frameSource.freshFrameWait.streaming)
                let shown = try HvfFramebufferAvailabilityFixture.contents(view)
                let transition = pause == .running ? "disk-full parking" : "\(pause)"
                view.frameSource.frameRequester.clock = {
                    XCTFail("A tick during \(transition) must not offer a frame request")
                    return 2
                }
                view.frameSource.freshFrameWait.loadSequence = { _ in
                    XCTFail("A tick during \(transition), or immediately after it, must not wait for a frame")
                    return 0
                }

                if pause == .running {
                    let log = path.deletingLastPathComponent().appendingPathComponent("run.log")
                    try Data("BVSTORAGE full errno=28 free=0 path=/System/Volumes/Data\n".utf8).write(to: log)
                    session.poll()
                    XCTAssertNotNil(session.diskFullPath)
                    XCTAssertEqual(session.pause, .running, "The warning alone does not change Pause UI or input")
                } else {
                    session.pause = pause
                }
                XCTAssertEqual(view.refreshFrame(at: 1), .repeated)
                XCTAssertTrue(try HvfFramebufferAvailabilityFixture.contents(view) === shown)
                XCTAssertFalse(view.frameSource.freshFrameWait.streaming)

                try HvfFramebufferAvailabilityFixture.update(UInt64(4), offset: 24, path: path)
                XCTAssertEqual(view.refreshFrame(at: 2), .presented(sequence: 4, previous: 2, published: 0))
                XCTAssertFalse(view.frameSource.freshFrameWait.streaming, "Presenting a retained frame must not restart the wait")
                XCTAssertEqual(try Self.request(path), first, "The paused ticks left the request word alone")

                if pause == .running {
                    session.pauseReported("BVPAUSE refused: a vCPU did not stop within 2s; the VM runs on")
                } else {
                    session.pause = .running
                }
                view.frameSource.frameRequester.clock = { 3 }
                XCTAssertEqual(view.refreshFrame(at: 3), .repeated)
                let resumed = try await Self.nextRequest(path, after: first)
                XCTAssertEqual(resumed, 3, "The first running tick requests a frame without waiting")
            }
        }
    }

    func testCoveringDisplayForgetsStreamAcrossPauseAndResume() async throws {
        final class Window: NSWindow {
            var covered = false
            override var occlusionState: NSWindow.OcclusionState { covered ? [] : [.visible] }
        }
        try await withView(marker: HvfFramebufferFrameRequester.marker) { view, _, _ in
            let session = try XCTUnwrap(view.session)
            session.beginOwnedInputBoot()
            session.connectionState = .booting
            let window = Window(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                                styleMask: [], backing: .buffered, defer: true)
            window.contentView = view
            defer { window.contentView = nil }
            let link = try XCTUnwrap(view.frameDisplayLink)
            view.refreshFrame(at: 0)
            XCTAssertTrue(view.frameSource.freshFrameWait.streaming)

            window.covered = true
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            XCTAssertTrue(link.isPaused)
            XCTAssertEqual(session.requestPause(), .requested)
            session.pauseReported("BVPAUSE paused")
            XCTAssertEqual(session.requestResume(), .requested)
            session.pauseReported("BVPAUSE resumed paused_ms=60000 vtimer_offset=0x2b")
            XCTAssertEqual(session.pause, .running)

            window.covered = false
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            XCTAssertFalse(link.isPaused)
            XCTAssertTrue(view.frameDisplayLink === link)
            var offers = 0
            view.frameSource.frameRequester.clock = { offers += 1; return 2 }
            view.frameSource.freshFrameWait.loadSequence = { _ in
                XCTFail("The first tick after reveal must not wait on the pre-pause stream")
                return 0
            }
            XCTAssertEqual(view.refreshFrame(at: 1), .repeated)
            XCTAssertEqual(offers, 1)
            XCTAssertFalse(view.frameSource.freshFrameWait.streaming)
        }
    }

    func testOnePollCanPauseAndResumeBeforeTheNextVisibleTick() async throws {
        try await withView(marker: HvfFramebufferFrameRequester.marker) { view, path, _ in
            let session = try XCTUnwrap(view.session)
            view.frameSource.frameRequester.clock = { 1 }
            view.refreshFrame(at: 0)
            _ = try await Self.nextRequest(path, after: 0)
            XCTAssertTrue(view.frameSource.freshFrameWait.streaming)

            let log = path.deletingLastPathComponent().appendingPathComponent("run.log")
            let paused = "BVPAUSE paused", resumed = "BVPAUSE resumed paused_ms=100 vtimer_offset=0x2b"
            try Data("\(paused)\n\(resumed)\n".utf8).write(to: log)
            session.poll()
            XCTAssertEqual(session.pause, .running)
            XCTAssertTrue(session.events.contains(.unknown(paused)))
            XCTAssertTrue(session.events.contains(.unknown(resumed)))

            view.frameSource.frameRequester.clock = { 2 }
            view.frameSource.freshFrameWait.loadSequence = { _ in
                XCTFail("The pre-pause frame stream must not cause a wait after resume")
                return 0
            }
            XCTAssertEqual(view.refreshFrame(at: 1), .repeated)
            let request = try await Self.nextRequest(path, after: 1)
            XCTAssertEqual(request, 2, "the first running tick still requests a frame")
        }
    }

    func testLateStreamingTickRequestsAndReadsAvailableFrameWithoutWaiting() async throws {
        try await withView(marker: 0x5145_5242) { view, path, _ in
            view.frameSource.frameRequester.clock = { 1 }
            view.refreshFrame(at: 0)
            _ = try await Self.nextRequest(path, after: 0)
            var waitChecks = 0
            view.frameSource.freshFrameWait.loadSequence = { _ in waitChecks += 1; return 0 }
            try HvfFramebufferAvailabilityFixture.update(UInt64(4), offset: 24, path: path)

            view.frameSource.frameRequester.clock = { 2 }
            let target = CACurrentMediaTime() - 1
            XCTAssertEqual(view.refreshFrame(at: target - 1.0 / 60, target: target),
                           .presented(sequence: 4, previous: 2, published: 0))
            XCTAssertEqual(waitChecks, 0)
            let posted = try await Self.nextRequest(path, after: 1)
            XCTAssertEqual(posted, 2, "A late tick still offers a request")

            let now = CACurrentMediaTime()
            XCTAssertEqual(view.refreshFrame(at: now, target: now + 60), .repeated)
            XCTAssertEqual(waitChecks, 1, "An on-time streaming tick still checks for a new frame")
        }
    }

    func testDisplayTickLeavesAWriterWithoutTheMarkAlone() async throws {
        try await withView(marker: 0) { view, path, original in
            view.frameSource.frameRequester.clock = {
                XCTFail("An unmarked writer must not receive a request")
                return 1
            }
            view.refreshFrame(at: 0)
            view.refreshFrame(at: 1)
            XCTAssertNotNil(view.layer?.contents)
            XCTAssertEqual(try Data(contentsOf: path), original)
        }
    }

    func testInterruptedWriteLeavesDisplayResponsiveAndKeepsOnlyLatestTick() async throws {
        let requests = Requests()
        let writing = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let requester = HvfFramebufferFrameRequester { descriptor, timestamp in
            if requests.record() {
                writing.signal()
                _ = release.wait(timeout: .now() + 5)
                errno = EINTR
                return
            }
            Self.write(descriptor, timestamp)
        }
        try await withView(marker: 0x5145_5242, requester: requester) { view, path, _ in
            defer { release.signal() }
            requester.clock = { 1 }
            view.refreshFrame(at: 0)
            let writerReached = await waitOffCooperativePool(writing, seconds: 2)
            XCTAssertTrue(writerReached)
            for tick in 1...12 {
                requester.clock = { UInt64(tick + 1) }
                view.refreshFrame(at: Double(tick))
            }
            XCTAssertNotNil(view.layer?.contents)
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(try Self.request(path), 0)

            release.signal()
            let written = try await Self.nextRequest(path, after: 0)
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(written, 13, "The write must use the final offered timestamp")
        }
    }

    func testPausedTickDiscardsQueuedRequestButLetsActiveWriteFinish() async throws {
        let writing = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let sender = DispatchQueue(label: "test.bridgevm.paused-frame-request")
        let requester = HvfFramebufferFrameRequester(queue: sender) { descriptor, timestamp in
            if timestamp == 1 {
                writing.signal()
                _ = release.wait(timeout: .now() + 5)
            }
            Self.write(descriptor, timestamp)
        }
        try await withView(marker: HvfFramebufferFrameRequester.marker, requester: requester) { view, path, _ in
            defer { release.signal() }
            let session = try XCTUnwrap(view.session)
            requester.clock = { 1 }
            view.refreshFrame(at: 0)
            let active = await waitOffCooperativePool(writing, seconds: 2)
            XCTAssertTrue(active)
            guard active else { return }
            requester.clock = { 2 }
            view.refreshFrame(at: 1, target: 0)

            session.pauseReported("BVPAUSE paused")
            XCTAssertEqual(view.refreshFrame(at: 2), .repeated)
            XCTAssertEqual(try Self.request(path), 0, "The first write is still blocked")
            release.signal()
            let drained = DispatchSemaphore(value: 0)
            sender.async { drained.signal() }
            let completed = await waitOffCooperativePool(drained, seconds: 2)
            XCTAssertTrue(completed)
            XCTAssertEqual(try Self.request(path), 1, "Only the already active write may finish")

            session.pauseReported("BVPAUSE resumed paused_ms=500 vtimer_offset=0x2b")
            requester.clock = { 3 }
            view.refreshFrame(at: 3)
            let resumed = try await Self.nextRequest(path, after: 2)
            XCTAssertEqual(resumed, 3)
        }
    }

    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var attempts = 0
        var count: Int { lock.withLock { attempts } }

        func record() -> Bool {
            lock.withLock {
                attempts += 1
                return attempts == 1
            }
        }
    }

    nonisolated private static func write(_ descriptor: Int32, _ timestamp: UInt64) {
        var little = timestamp.littleEndian
        _ = withUnsafeBytes(of: &little) { Darwin.pwrite(descriptor, $0.baseAddress, 8, 32) }
    }

    private static func nextRequest(_ path: URL, after prior: UInt64) async throws -> UInt64 {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            let posted = try request(path)
            if posted > prior { return posted }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        XCTFail("The writer did not receive the request")
        return prior
    }

    /// A published 1x1 BVFB frame whose writer marks bytes 40..44 with `marker`.
    private func withView(marker: UInt32, requester: HvfFramebufferFrameRequester = HvfFramebufferFrameRequester(),
                          _ body: (FBLayerView, URL, Data) async throws -> Void) async throws {
        let root = LibraryDeletionTestDirectory.temporary.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var frame = Data(count: 68)
        let words: [(Int, UInt32)] = [(0, 0x42564642), (4, 1), (8, 1), (12, 1), (16, 4), (24, 2), (40, marker), (64, 0xff112233)]
        for (offset, value) in words {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { frame.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        let path = root.appendingPathComponent("display.fb")
        try frame.write(to: path)
        let config = HvfEngineConfig(targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: false, shareHostDir: nil,
            shareGuestDir: nil, virtioNet: false, virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("agent.ctl").path)
        let session = HvfEngineSession(config: config, repoRoot: root) { _ in false }
        session.frameSource.frameRequester = requester
        let view = FBLayerView(session: session)
        defer { view.teardown() }
        try await body(view, path, frame)
        withExtendedLifetime(session) {}
    }

    private static func request(_ path: URL) throws -> UInt64 {
        let bytes = try Data(contentsOf: path)
        return bytes[32..<40].reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }
}
#endif
