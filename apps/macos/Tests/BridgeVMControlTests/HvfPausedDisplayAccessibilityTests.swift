import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// The paused overlay covers the VM display, which VoiceOver sees only as a picture. A full disk pauses Windows
/// under the user's hands: every key is dropped from then on, and the overlay's sentence was never spoken.
/// The window is deferred and never shown.
@MainActor
final class HvfPausedDisplayAccessibilityTests: XCTestCase {
    private final class Spoken { var lines: [String] = [] }

    func testADiskFullPauseOverTheDisplayIsAnnounced() async throws {
        let spoken = Spoken(), original = HvfNoticeAnnouncement.post
        HvfNoticeAnnouncement.post = { spoken.lines.append($0) }
        defer { HvfNoticeAnnouncement.post = original }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bridgevm-paused-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = HvfEngineConfig(targetDiskPath: "target", uefiVarsPath: "vars", evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("agent.ctl").path)
        let session = HvfEngineSession(config: config, repoRoot: root) { _ in true }
        let host = NSHostingView(rootView: HvfPausedDisplayOverlay(session: session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        // Display 2's overlay is up at the same time and doesn't repeat the sentence.
        let second = NSHostingView(rootView: HvfPausedDisplayOverlay(session: session, announces: false))
        let secondWindow = NSWindow(contentRect: window.frame, styleMask: [], backing: .buffered, defer: true)
        secondWindow.isReleasedWhenClosed = false
        secondWindow.contentView = second
        defer { secondWindow.contentView = nil }
        await settle(host)
        await settle(second)
        XCTAssertEqual(host.fittingSize.height, 0, "precondition: running, no overlay")

        session.storageReported("BVSTORAGE full errno=28 free=0 path=/System/Volumes/Data")
        session.pauseReported("BVPAUSE paused")
        await settle(host)
        XCTAssertEqual(session.pauseNotice, HvfEngineSession.diskFullNotice)
        await settle(second)
        XCTAssertGreaterThan(host.fittingSize.height, 0, "the paused overlay is up")
        XCTAssertGreaterThan(second.fittingSize.height, 0, "and on Display 2")
        XCTAssertEqual(spoken.lines, [HvfEngineSession.diskFullNotice], "VoiceOver hears why and what to do")

        // Windows ran again and filled the drive once more: paused again, and said again.
        session.pauseReported("BVPAUSE resumed paused_ms=100 vtimer_offset=0x2b")
        await settle(host)
        session.storageReported("BVSTORAGE full errno=28 free=0 path=/System/Volumes/Data")
        session.pauseReported("BVPAUSE paused")
        await settle(host)
        XCTAssertEqual(spoken.lines, [HvfEngineSession.diskFullNotice, HvfEngineSession.diskFullNotice])
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<5 { await Task.yield() }
        host.layoutSubtreeIfNeeded()
    }
}
