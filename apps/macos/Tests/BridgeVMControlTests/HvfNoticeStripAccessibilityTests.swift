import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// Up to a dozen strips stack over the VM display, which VoiceOver sees only as a picture: each strip and
/// its close button say which notice they are, and a strip says its sentence once as it appears there.
/// The window is deferred and never shown.
@MainActor
final class HvfNoticeStripAccessibilityTests: XCTestCase {
    private final class Model: ObservableObject {
        @Published var renders = 0
        var bodies = 0 // not published: counting a render must not cause one
    }

    private struct Host: View {
        @ObservedObject var model: Model
        let overDisplay: Bool

        var body: some View {
            HvfNoticeStrip(identifier: "test.low-space", title: "low disk space notice",
                           announcement: "Only 2 GB is left.", dismiss: {}) {
                let _ = model.bodies += 1
                Text("Only 2 GB is left. Render \(model.renders)")
            }
            .environment(\.hvfAnnouncesNotices, overDisplay)
        }
    }

    private final class Spoken { var lines: [String] = [] }

    /// Records the announcements instead of posting them.
    private func listening() -> (Spoken, () -> Void) {
        let spoken = Spoken(), original = HvfNoticeAnnouncement.post
        HvfNoticeAnnouncement.post = { spoken.lines.append($0) }
        return (spoken, { HvfNoticeAnnouncement.post = original })
    }

    func testTheCloseButtonNamesItsNotice() {
        XCTAssertEqual(HvfNoticeStrip<EmptyView>.dismissLabel("low disk space notice"), "Dismiss the low disk space notice")
    }

    func testOverTheDisplayAStripSaysItsSentenceOnceAsItAppears() async {
        let (spoken, restore) = listening()
        defer { restore() }
        let model = Model()
        let host = await hosted(Host(model: model, overDisplay: true))
        defer { host.window?.contentView = nil }
        XCTAssertEqual(spoken.lines, ["Only 2 GB is left."])
        let rendered = model.bodies
        for _ in 0..<3 { model.renders += 1; await settle(host) }
        XCTAssertGreaterThan(model.bodies, rendered, "the strip rendered again")
        XCTAssertEqual(spoken.lines, ["Only 2 GB is left."], "a re-render is not a new notice")
    }

    /// The dashboard and Settings lists show some of the same strips, where VoiceOver reads them as usual.
    func testAStripOutsideTheDisplayStaysQuiet() async {
        let (spoken, restore) = listening()
        defer { restore() }
        let host = await hosted(Host(model: Model(), overDisplay: false))
        defer { host.window?.contentView = nil }
        XCTAssertGreaterThan(host.fittingSize.height, 0, "the strip is there")
        XCTAssertEqual(spoken.lines, [])
    }

    /// Closed, then input recovers and stops again: a new problem, so the strip comes back.
    func testAClosedInputNoticeReturnsWhenInputStopsAgain() async throws {
        let (spoken, restore) = listening()
        defer { restore() }
        enhanced(true)
        defer { enhanced(false) }
        let session = session()
        session.inputStopped = true
        let host = await hosted(HvfDisplayNoticeStrips(session: session).environment(\.hvfAnnouncesNotices, true))
        defer { host.window?.contentView = nil }
        let close = try XCTUnwrap(element("bridgevm.display.input-stopped.close", in: host))
        _ = close.perform(NSSelectorFromString("accessibilityPerformPress"))
        await settle(host)
        XCTAssertNil(element("bridgevm.display.input-stopped.close", in: host), "closed")
        session.inputStopped = false; await settle(host)
        session.inputStopped = true; await settle(host)
        XCTAssertNotNil(element("bridgevm.display.input-stopped.close", in: host), "shown again")
        XCTAssertEqual(spoken.lines, [HvfDisplayNoticeStrips.inputStopped, HvfDisplayNoticeStrips.inputStopped])
    }

    /// The VM window said why a pause or suspend failed only on the paused overlay, which goes as Windows runs on.
    func testAFailedSuspendOrPauseIsSaidOnceWhileTheVMRunsAndCloses() async throws {
        let (spoken, restore) = listening()
        defer { restore() }
        enhanced(true)
        defer { enhanced(false) }
        let session = session()
        let host = await hosted(ZStack {
            HvfPausedDisplayOverlay(session: session)
            HvfDisplayNoticeStrips(session: session)
        }.environment(\.hvfAnnouncesNotices, true))
        defer { host.window?.contentView = nil }
        let id = "bridgevm.display.pause-failed.close"

        session.pause = .suspending; await settle(host)
        let failure = "BVSUSPEND failed: the Guest Tools drive is attached; restart Windows first"
        session.suspendReported(failure); await settle(host)
        let close = try XCTUnwrap(element(id, in: host), "the window says why")
        XCTAssertEqual(spoken.lines, [HvfSuspend.failedNotice(failure)])
        _ = close.perform(NSSelectorFromString("accessibilityPerformPress")); await settle(host)
        XCTAssertNil(element(id, in: host), "closed")
        XCTAssertNil(session.pauseNotice)

        // The late reason replaces the timeout's sentence without the strip going away in between.
        spoken.lines = []
        session.pauseNotice = "No answer yet."; await settle(host)
        session.suspendReported("BVSUSPEND failed: No space left on device"); await settle(host)
        XCTAssertEqual(spoken.lines, ["No answer yet.", HvfSuspend.failedNotice("No space left")])

        // Paused: the overlay says it, and only the overlay.
        spoken.lines = []
        session.pauseNotice = nil; await settle(host)
        session.storageReported("BVSTORAGE full errno=28 free=0 path=/System/Volumes/Data")
        session.pauseReported("BVPAUSE paused"); await settle(host)
        XCTAssertNil(element(id, in: host))
        XCTAssertEqual(spoken.lines, [HvfEngineSession.diskFullNotice])

        session.pauseReported("BVPAUSE refused: vCPUs did not park"); await settle(host)
        XCTAssertNotNil(element(id, in: host))
        XCTAssertEqual(spoken.lines.count, 2)

        // Not a failure: it comes and goes with every Linux resume.
        session.pauseNotice = HvfLinuxGuest.clockNotice; await settle(host)
        XCTAssertNil(element(id, in: host))
        XCTAssertEqual(spoken.lines.count, 2)
    }

    /// A failed print job or link was said only on the library's dashboard, away from the VM window.
    func testAFailedPrintJobOrLinkIsSaidOnceOverTheDisplayAndCloses() async throws {
        let (spoken, restore) = listening()
        defer { restore() }
        enhanced(true)
        defer { enhanced(false) }
        let session = session()
        let host = await hosted(HvfDisplayNoticeStrips(session: session).environment(\.hvfAnnouncesNotices, true))
        defer { host.window?.contentView = nil }

        func check(_ id: String, _ text: () -> String?, _ show: [() -> Void]) async throws {
            spoken.lines = []
            var expected: [String] = []
            for show in show {
                show(); await settle(host)
                expected.append(try XCTUnwrap(text()))
                XCTAssertNotNil(element(id, in: host), id)
                session.objectWillChange.send(); await settle(host)
                XCTAssertEqual(spoken.lines, expected, "each sentence once")
            }
            let close = try XCTUnwrap(element(id + ".close", in: host), id)
            _ = close.perform(NSSelectorFromString("accessibilityPerformPress")); await settle(host)
            XCTAssertNil(element(id, in: host), "closed")
            XCTAssertNil(text())
        }
        try await check("bridgevm.display.print-to-mac", { session.printNotice.text },
                        [{ session.printNotice.show(.tooLarge) }, { session.printNotice.show(.notSaved) }])
        try await check("bridgevm.display.guest-links", { session.guestLinkNotice.text },
                        [{ session.guestLinkNotice.show(.tooFrequent(host: "example.org")) },
                         { session.guestLinkNotice.show(.failed(host: "example.net")) }])
    }

    /// The progress sentence becomes the result without the strip going away in between.
    func testASnapshotsResultIsSaidOnceOverTheDisplayAndAgainForTheNextSnapshot() async {
        let (spoken, restore) = listening()
        defer { restore() }
        let session = session()
        let host = await hosted(HvfDisplayNoticeStrips(session: session).environment(\.hvfAnnouncesNotices, true))
        defer { host.window?.contentView = nil }
        let progress = "Creating snapshot…", failure = HvfLiveSnapshot.failedText("")
        for text in [progress, failure] {
            session.quickSnapshotNotice = text; await settle(host)
            session.objectWillChange.send(); await settle(host)
        }
        XCTAssertEqual(spoken.lines, [progress, failure])

        // The next one fails the same way before the window draws its progress.
        spoken.lines = []
        session.quickSnapshotNotice = progress
        session.quickSnapshotNotice = failure; await settle(host)
        session.objectWillChange.send(); await settle(host)
        XCTAssertEqual(spoken.lines, [failure])

        session.quickSnapshotNotice = nil; await settle(host)
        XCTAssertEqual(spoken.lines, [failure], "closing it says nothing")
    }

    private func session() -> HvfEngineSession {
        let config = HvfEngineConfig(targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: "/none", watchdogMs: nil,
            ramMiB: 6144, smpCpus: 4, clipboardSync: true, shareHostDir: nil, shareGuestDir: nil, virtioNet: true,
            virtioGpu3d: false, nvmeBufferedIO: true, ctlFilePath: "/none/agent.ctl")
        return HvfEngineSession(config: config, repoRoot: URL(fileURLWithPath: "/")) { _ in false }
    }

    /// SwiftUI builds its accessibility tree only for an assistive client.
    private func enhanced(_ on: Bool) {
        _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                         with: on as NSNumber, with: "AXEnhancedUserInterface")
    }

    /// The element with identifier `id` in the SwiftUI accessibility tree under `root`.
    private func element(_ id: String, in root: NSObject) -> NSObject? {
        func get(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return root.responds(to: selector) ? root.perform(selector)?.takeUnretainedValue() : nil
        }
        if get("accessibilityIdentifier") as? String == id { return root }
        return (get("accessibilityChildren") as? [Any] ?? []).lazy.compactMap { $0 as? NSObject }
            .compactMap { self.element(id, in: $0) }.first
    }

    private var windows: [NSWindow] = [] // a view doesn't keep its window

    private func hosted<V: View>(_ view: V) async -> NSHostingView<V> {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 120),
                              styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        windows.append(window)
        await settle(host)
        return host
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<5 { await Task.yield() }
        host.layoutSubtreeIfNeeded()
    }
}
