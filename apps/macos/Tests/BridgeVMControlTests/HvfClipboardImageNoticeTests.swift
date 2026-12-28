import Combine
import Foundation
import XCTest
@testable import BridgeVMControl

/// The too-large image notice follows the probe's exact clipboard lines; it is informational only.
final class HvfClipboardImageNoticeTests: XCTestCase {
    private let macTooLarge = "BVAGENT CLIPSYNC skip image too-large bytes=40000000 width=9000 height=9000 limit-bytes=33554432 limit-side=16384 t=812"
    private let windowsTooLarge = "BVAGENT CLIPSYNC refused guest-image too-large bytes=0 width=20000 height=300 limit-bytes=33554432 limit-side=16384 t=913"

    @MainActor
    private func session() -> HvfEngineSession {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = HvfEngineConfig(targetDiskPath: root.appendingPathComponent("disk").path,
            uefiVarsPath: root.appendingPathComponent("vars").path, evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("agent.ctl").path)
        return HvfEngineSession(config: config, repoRoot: root) { _ in false }
    }

    @MainActor
    private func feed(_ session: HvfEngineSession, _ lines: [String]) {
        for event in BvAgentEvent.parse(lines: lines) { session.handle(event) }
    }

    @MainActor
    func testOversizedImagesNameTheSourceAndDestination() {
        let session = session()
        XCTAssertNil(session.clipboardImageNotice.displayed)
        feed(session, [macTooLarge + "\r"])
        XCTAssertEqual(session.clipboardImageNotice.shown, .macImageTooLarge)
        XCTAssertEqual(session.clipboardImageNotice.displayed?.text, "The image copied on your Mac is too large to send to Windows.")
        feed(session, [windowsTooLarge])
        XCTAssertEqual(session.clipboardImageNotice.shown, .windowsImageTooLarge)
        XCTAssertEqual(session.clipboardImageNotice.displayed?.text, "The image copied in Windows is too large to send to your Mac.")
        XCTAssertEqual(session.clipboardImageNotice.displayed?.help.contains("128 MiB and 16,384 pixels on each side"), true)
    }

    /// A file copy over the limits, either way (agent_console/clip_files.rs): the Mac copy's
    /// names still go as its text under the same copy number, which keeps the notice.
    @MainActor
    func testFileCopiesOverTheLimitsShowTheirOwnNotice() {
        let mac = "BVAGENT CLIPSYNC skip host-files too-large files=300 bytes=0 copy=3 t=500"
        let windows = "BVAGENT CLIPSYNC refused guest-files too-large files=2 bytes=70000000 copy=4 t=600"
        let session = session()
        feed(session, [mac])
        let limitMessage = "The selection exceeds the clipboard limits. Windows can receive only the file names."
        XCTAssertEqual(session.clipboardImageNotice.displayed?.text, limitMessage, "the names have not been sent yet")
        feed(session, ["BVAGENT CLIPSYNC host->guest bytes=40 copy=3 t=501"])
        XCTAssertEqual(session.clipboardImageNotice.shown, .macFilesTooLarge)
        XCTAssertEqual(session.clipboardImageNotice.displayed?.text, limitMessage)
        XCTAssertEqual(session.clipboardImageNotice.displayed?.help.contains("64 MiB"), true)
        XCTAssertEqual(session.clipboardImageNotice.displayed?.help.contains("Drag the selection onto the VM window"), true, "what to do instead")
        XCTAssertEqual(session.clipboardImageNotice.displayed?.help.contains("an empty area of the Windows desktop"), true,
                       "Dropping on a folder window can move the files into that folder instead.")
        feed(session, [windows])
        XCTAssertEqual(session.clipboardImageNotice.shown, .windowsFilesTooLarge)
        XCTAssertEqual(session.clipboardImageNotice.displayed?.text, "The Windows selection exceeds the clipboard limits for copying files to your Mac.")
        XCTAssertEqual(session.clipboardImageNotice.displayed?.help.contains("shared folder"), true, "what to do instead")
        feed(session, ["BVAGENT CLIPSYNC guest->host files=1 bytes=5 copy=5 t=700"])
        XCTAssertNil(session.clipboardImageNotice.shown, "a later copy clears it")
        feed(session, ["BVAGENT CLIPSYNC refused guest-files unsafe-path files=1 bytes=5 copy=6 t=800"])
        XCTAssertNil(session.clipboardImageNotice.shown, "a refusal for another reason is not explained")
        feed(session, ["BVAGENT CLIPSYNC skip host-files unreadable files=2 bytes=0 copy=7 t=900",
                       "BVAGENT CLIPSYNC host->guest bytes=6 copy=7 t=901"])
        XCTAssertEqual(session.clipboardImageNotice.shown, .macFilesUnreadable)
        XCTAssertEqual(session.clipboardImageNotice.displayed?.text, "Your Mac couldn’t read the full selection. Windows can receive only the file names.")
    }

    /// The limits a too-large line names depend on the guest agent; a large copy the receiving
    /// side has no room for gets its own notice.
    @MainActor
    func testFileNoticesNameTheLineLimitsAndTheMissingRoom() {
        let session = session()
        feed(session, ["BVAGENT CLIPSYNC refused guest-files too-large files=4097 bytes=0 limit-files=4096 limit-bytes=17179869184 copy=3 t=5"])
        XCTAssertEqual(session.clipboardImageNotice.shown, .windowsFilesTooLarge)
        XCTAssertEqual(session.clipboardImageNotice.displayed?.help.contains("up to 4096 items and 16 GiB in total"), true)
        feed(session, ["BVAGENT CLIPSYNC skip host-files too-large files=300 bytes=0 limit-files=256 limit-bytes=67108864 copy=4 t=6"])
        XCTAssertEqual(session.clipboardImageNotice.shown, .macFilesTooLarge)
        feed(session, ["BVAGENT CLIPSYNC host->guest ERR CLIPSET"])
        XCTAssertEqual(session.clipboardImageNotice.displayed?.text, "The selection exceeds the clipboard limits. Windows can receive only the file names.")
        XCTAssertEqual(session.clipboardImageNotice.displayed?.help.contains("up to 256 items and 64 MiB in total"), true)
        feed(session, ["BVAGENT CLIPSYNC refused guest-files low-space files=1 bytes=9000000000 copy=5 t=7"])
        XCTAssertEqual(session.clipboardImageNotice.shown, .windowsFilesLowSpace)
        XCTAssertEqual(session.clipboardImageNotice.displayed?.text, "Your Mac doesn’t have enough space for the files copied in Windows.")
        XCTAssertEqual(session.clipboardImageNotice.displayed?.help.contains("2 GiB"), true)
        feed(session, ["BVAGENT CLIPSYNC skip host-files guest-full files=1 bytes=9000000000 copy=6 t=8"])
        XCTAssertEqual(session.clipboardImageNotice.shown, .macFilesGuestFull)
        XCTAssertEqual(session.clipboardImageNotice.displayed?.text, "Windows doesn’t have enough space for the files copied on your Mac.")
        feed(session, ["BVAGENT CLIPSYNC guest->host files=1 bytes=5 copy=7 t=9"])
        XCTAssertNil(session.clipboardImageNotice.shown, "a later copy clears it")
    }

    /// One row per notice transition: the lines in order, then the notice left showing. The
    /// notice stays with the copy it names; only a later copy or a reset clears it.
    @MainActor
    func testTheNoticeStaysWithItsCopyUntilALaterCopy() {
        let windows = "BVAGENT CLIPSYNC refused guest-image too-large bytes=0 width=20000 height=300 limit-bytes=33554432 limit-side=16384 copy=5 t=913"
        let mac = "BVAGENT CLIPSYNC skip image too-large bytes=40000000 width=9000 height=9000 limit-bytes=33554432 limit-side=16384 copy=7 t=812"
        let rows: [(String, [String], HvfClipboardImageNotice.Kind?)] = [
            ("Windows image refused, its text synced",
             [windows, "BVAGENT CLIPSYNC guest->host bytes=4 copy=5 t=914"], .windowsImageTooLarge),
            ("Mac image skipped, its text synced",
             [mac, "BVAGENT CLIPSYNC host->guest bytes=4 copy=7 t=815"], .macImageTooLarge),
            ("a late line about an earlier copy",
             [windows, "BVAGENT CLIPSYNC host->guest bytes=2 copy=4 t=915"], .windowsImageTooLarge),
            ("a later Windows copy",
             [windows, "BVAGENT CLIPSYNC guest->host bytes=4 copy=5 t=914", "BVAGENT CLIPSYNC guest->host bytes=9 copy=6 t=990"], nil),
            ("a later Mac copy",
             [mac, "BVAGENT CLIPSYNC host->guest image bytes=4096 width=64 height=32 copy=8 t=990"], nil),
            ("the other side copies later",
             [windows, "BVAGENT CLIPSYNC host->guest bytes=3 copy=6 t=990"], nil),
            ("a later copy refused for another reason",
             [windows, "BVAGENT CLIPSYNC refused guest-image unexpected-path bytes=33 width=3 height=2 limit-bytes=33554432 limit-side=16384 copy=6 t=990"], nil),
            ("a later copy over the limit too",
             [windows, mac.replacingOccurrences(of: "copy=7", with: "copy=6")], .macImageTooLarge),
            ("startup: the Mac image skipped once images are on",
             ["BVAGENT CLIPSYNC host->guest bytes=4 copy=1 t=50", "BVAGENT CLIPSYNC images on t=60",
              mac.replacingOccurrences(of: "copy=7", with: "copy=2"), "BVAGENT CLIPSYNC host->guest bytes=4 copy=2 t=70"], .macImageTooLarge),
            ("startup: a Windows image refused with its text",
             [windows.replacingOccurrences(of: "copy=5", with: "copy=1"), "BVAGENT CLIPSYNC guest->host bytes=4 copy=1 t=914"], .windowsImageTooLarge),
            ("other clipboard lines",
             [windows, "BVAGENT CLIPSYNC images on t=7",
              "BVAGENT CLIPSYNC test pasteboard (not the user's clipboard)"], .windowsImageTooLarge),
            ("a later text refusal from a probe without copy numbers",
             [windows, "BVAGENT CLIPSYNC skip bytes=9000 too-large t=8"], .macTextTooLarge),
            ("the same image under a new caption is refused again",
             [windows, "BVAGENT CLIPSYNC guest->host bytes=1 copy=5 t=914",
              windows.replacingOccurrences(of: "copy=5", with: "copy=6"), "BVAGENT CLIPSYNC guest->host bytes=1 copy=6 t=990"],
             .windowsImageTooLarge),
            ("the same image and caption polled again", [windows, "BVAGENT CLIPSYNC guest->host bytes=1 copy=5 t=914"],
             .windowsImageTooLarge),
            ("the image dropped to text only",
             [windows, "BVAGENT CLIPSYNC guest->host bytes=1 copy=5 t=914", "BVAGENT CLIPSYNC guest->host unchanged copy=6 t=990"], nil),
            ("a new image",
             [windows, "BVAGENT CLIPSYNC guest->host bytes=1 copy=5 t=914",
              "BVAGENT CLIPSYNC guest->host image bytes=233 width=8 height=9 copy=6 t=990"], nil),
            ("the Mac drops its image",
             [mac, "BVAGENT CLIPSYNC host->guest bytes=1 copy=7 t=815", "BVAGENT CLIPSYNC host->guest unchanged copy=8 t=990"], nil),
            ("a guest reset", [windows, HvfGuestResetRecord.processRecreation], nil),
            ("a probe without copy numbers", [macTooLarge, "BVAGENT CLIPSYNC guest->host bytes=5 t=991"], nil),
        ]
        var failures: [String] = []
        for (name, lines, expected) in rows {
            let session = session()
            feed(session, lines)
            if session.clipboardImageNotice.shown != expected {
                failures.append("\(name): \(String(describing: session.clipboardImageNotice.shown))")
            }
        }
        let session = session()
        feed(session, [windows])
        session.resetObservedRuntimeState(clearEvents: true)
        if session.clipboardImageNotice.shown != nil { failures.append("session reset") }
        XCTAssertEqual(failures, [])
    }

    @MainActor
    func testOversizedTextExplainsTheTransferDirectionUntilTheNextCopy() {
        let session = session()
        let cases: [(String, HvfClipboardImageNotice.Kind)] = [
            ("BVAGENT CLIPSYNC skip bytes=8193 too-large copy=2 t=2001", .macTextTooLarge),
            ("BVAGENT CLIPSYNC refused guest-text too-large bytes=8388609 limit=8388608 refusals=1 copy=2 t=2000", .windowsTextTooLarge)
        ]
        for (line, kind) in cases {
            feed(session, ["BVAGENT CMD example exit=0", line, "BVAGENT END example"])
            XCTAssertNil(session.clipboardImageNotice.shown)
            feed(session, [line])
            XCTAssertEqual(session.clipboardImageNotice.shown, kind)
            XCTAssertTrue(session.clipboardImageNotice.displayed?.help.contains("shared folder") == true)
            feed(session, ["BVAGENT CLIPSYNC host->guest bytes=6 copy=3 t=2010"])
            XCTAssertNil(session.clipboardImageNotice.shown)
        }
    }

    @MainActor
    func testLinuxTextLimitNamesBothDirectionsAndClearsOnRecovery() {
        let session = session()
        session.config.linuxGuest = true
        let skipped = "BVAGENT CLIPSYNC linux-text too-large from=guest"
        feed(session, ["BVAGENT CMD sample exit=0", skipped, "BVAGENT END sample"])
        XCTAssertNil(session.clipboardImageNotice.shown)
        feed(session, [skipped + "\r"])
        XCTAssertEqual(session.clipboardImageNotice.displayed?.text, "The text copied in Linux is too large to send to your Mac.")
        XCTAssertTrue(session.clipboardImageNotice.displayed?.help.contains("8 MiB") == true)
        feed(session, ["BVAGENT CLIPSYNC linux-text resumed"])
        XCTAssertNil(session.clipboardImageNotice.shown)
        feed(session, ["BVAGENT CLIPSYNC linux-text too-large from=host"])
        XCTAssertEqual(session.clipboardImageNotice.displayed?.text, "The text copied on your Mac is too large to send to Linux.")
        feed(session, ["BVAGENT CLIPSYNC off"])
        XCTAssertNil(session.clipboardImageNotice.shown)
    }

    /// The runtime logs a refused Windows text and, in the same poll, that the Mac keeps its copy.
    @MainActor
    func testARefusedWindowsTextStaysShownThroughItsOwnUnchangedLine() {
        let session = session()
        feed(session, ["BVAGENT CLIPSYNC refused guest-text too-large bytes=10485760 limit=8388608 refusals=1 copy=4 t=3000",
                       "BVAGENT CLIPSYNC guest->host unchanged copy=4 t=3000"])
        XCTAssertEqual(session.clipboardImageNotice.shown, .windowsTextTooLarge)
    }

    @MainActor
    func testOtherClipboardLinesAndCommandOutputLeaveTheNoticeAlone() {
        let session = session()
        feed(session, ["BVAGENT CLIPSYNC skip html too-large bytes=4200000 limit=4194304 copy=2 t=5",
                       "BVAGENT CLIPSYNC refused guest-image unexpected-path bytes=33 width=3 height=2 limit-bytes=33554432 limit-side=16384 t=6",
                       "BVAGENT CLIPSYNC images on t=7",
                       "BVAGENT CMD type notes.txt exit=0", macTooLarge, "BVAGENT END type notes.txt"])
        XCTAssertNil(session.clipboardImageNotice.shown)
    }

    func testSyncLinesCarryTheirCopyNumber() {
        XCTAssertEqual(BvAgentEvent.parse(lines: ["BVAGENT CLIPSYNC guest->host bytes=4 copy=5 t=914"]),
                       [.clipSync(direction: .guestToHost, bytes: 4, tMs: 914, copy: 5)])
    }

    func testImageSyncLinesStillParseAsClipboardSyncs() {
        XCTAssertEqual(BvAgentEvent.parse(lines: ["BVAGENT CLIPSYNC host->guest image bytes=4096 width=64 height=32 t=990"]),
                       [.clipSync(direction: .hostToGuest, bytes: 4096, tMs: 990)])
        XCTAssertEqual(BvAgentEvent.parse(lines: ["BVAGENT CLIPSYNC guest->host image bytes=77 width=1 height=1 t=12"]),
                       [.clipSync(direction: .guestToHost, bytes: 77, tMs: 12)])
        XCTAssertEqual(BvAgentEvent.parse(lines: [macTooLarge]), [.unknown(macTooLarge)])
    }
}
