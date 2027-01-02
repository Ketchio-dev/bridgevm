import Foundation
#if canImport(AppKit)
import AppKit
#endif
import XCTest
@testable import BridgeVMControl

/// Drops follow the runtime's `BVAGENT DROP` lines (agent_console/file_drop.rs) to one notice.
@MainActor
final class HvfFileDropQueueTests: XCTestCase {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bvdrop-queue-\(UUID().uuidString)")
    }

    private func summary(files: Int, bytes: Int64, skipped: Int = 0) -> HvfFileDropStaging.Summary {
        var summary = HvfFileDropStaging.Summary()
        summary.files = files
        summary.bytes = bytes
        summary.skipped = skipped
        return summary
    }

    private func session(root: URL) -> HvfEngineSession {
        let config = HvfEngineConfig(targetDiskPath: root.appendingPathComponent("disk").path,
            uefiVarsPath: root.appendingPathComponent("vars").path, evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: false, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("metadata/hvf.ctl").path)
        return HvfEngineSession(config: config, repoRoot: root) { _ in false }
    }

    func testMenuCopiesFilesAndFoldersWithoutOpeningThemOrSendingToAnotherBoot() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let item = root.appendingPathComponent("Notes.txt")
        try Data([1]).write(to: item)
        try Data([2]).write(to: folder.appendingPathComponent("inside"))
        let session = session(root: root)
        session.connectionState = .connected(host: "WIN")
        XCTAssertFalse(HvfVirtualMachineMenuState(session: session).copiesFiles)
        session.serviceStarted = true
        let boot = session.guestBoot
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).copiesFiles)
        XCTAssertNil(session.copySelectedFiles([], boot: boot))
        session.pause = .paused
        XCTAssertNil(session.copySelectedFiles([item], boot: boot))
        session.pause = .running
        session.guestAsleep = true
        XCTAssertNil(session.copySelectedFiles([item], boot: boot))
        session.guestAsleep = false
        session.guestBootChanged()
        session.serviceStarted = true
        XCTAssertNil(session.copySelectedFiles([item], boot: boot))
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.config.ctlFilePath))
        let work = try XCTUnwrap(session.copySelectedFiles([item, folder], boot: session.guestBoot))
        await work.value
        let lines = try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        let parts = try XCTUnwrap(lines.first).split(separator: " ")
        XCTAssertEqual(parts.first, "BVDROP")
        XCTAssertEqual(parts.count, 3, "no open or drop-at flag")
        let path = try XCTUnwrap(Data(base64Encoded: String(try XCTUnwrap(parts.last))))
        let staged = URL(fileURLWithPath: String(decoding: path, as: UTF8.self))
        XCTAssertEqual(try Data(contentsOf: staged.appendingPathComponent("Notes.txt")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: staged.appendingPathComponent("Folder/inside")), Data([2]))
        session.config.linuxGuest = true
        XCTAssertFalse(session.canCopyFilesFromMac)
        session.linuxAgentReady = true
        XCTAssertTrue(session.canCopyFilesFromMac)
    }

    func testRuntimeLinesBecomeProgressThenDoneAndTheStagingFolderGoes() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = HvfFileDropQueue()
        let job = queue.begin(in: root)
        try FileManager.default.createDirectory(at: job.staging, withIntermediateDirectories: true)
        XCTAssertEqual(queue.notice?.text, "Preparing to copy…")
        queue.staged(job.id, summary(files: 2, bytes: 3000, skipped: 1), sent: true)
        queue.consume(.unknown("BVAGENT DROP start \(job.id) files=2 bytes=3000 t=10"))
        XCTAssertEqual(queue.notice?.text.hasPrefix("Copying to Windows · 0 of 2 files · 0 B / "), true)
        queue.consume(.unknown("BVAGENT DROP progress \(job.id) files=1/2 bytes=2000/3000 t=20\r"))
        XCTAssertEqual(queue.notice?.text.hasPrefix("Copying to Windows · 1 of 2 files · "), true)
        queue.consume(.unknown("BVAGENT DROP done \(job.id) files=2 bytes=3000 ms=5 chunks=2 chunk_avg_us=9 t=30"))
        XCTAssertEqual(queue.notice?.failed, false)
        XCTAssertEqual(queue.notice?.text.hasPrefix("Copied to the Windows desktop (2 files, "), true)
        XCTAssertEqual(queue.notice?.text.hasSuffix("Skipped 1 unsupported item (symbolic links or special files)."), true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.staging.path))
    }

    func testItemsTheMacCouldNotReadAreNamedAndTheNoticeStays() {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = HvfFileDropQueue()
        let job = queue.begin(in: root)
        var staged = summary(files: 1, bytes: 0)
        staged.couldNotRead("locked.txt")
        staged.couldNotRead("other.txt")
        queue.staged(job.id, staged, sent: true)
        queue.consume(.unknown("BVAGENT DROP done \(job.id) files=1 bytes=0"))
        XCTAssertEqual(queue.notice, .init(text: "Copied to the Windows desktop (1 file, 0 B). Your Mac couldn’t read “locked.txt” and 1 other item. Check the selection in Finder.",
                                           failed: true))
        let partial = queue.begin(in: root)
        var selection = summary(files: 2, bytes: 8)
        selection.couldNotRead("gone.txt")
        queue.staged(partial.id, selection, sent: true)
        queue.consume(.unknown("BVAGENT DROP failed \(partial.id) guest-error files=1/2 bytes=4/8"))
        XCTAssertTrue(queue.notice?.text.contains("Copied 1 of 2 files. Your Mac couldn’t read “gone.txt”") == true)

        let none = queue.begin(in: root)
        queue.nothingToCopy(none.id, summary: staged)
        XCTAssertEqual(queue.notice?.text, "Nothing was copied. Your Mac couldn’t read “locked.txt” and 1 other item. Check the selection in Finder.")
    }

    /// A finished drop's staged tree leaves its place at once and is deleted in the background (20,000
    /// cloned files took 0.6 s to delete on the main actor). The first drop of a run also deletes what an
    /// earlier run left aside.
    func testStagingIsRenamedAsideAndDeletedInTheBackground() async throws {
        let base = scratch()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let root = base.appendingPathComponent("drops")
        let leftover = base.appendingPathComponent("drops.\(UUID().uuidString).discarded/photos")
        try fm.createDirectory(at: leftover, withIntermediateDirectories: true)
        let unrelated = base.appendingPathComponent("drops.previous.discarded")
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let note = unrelated.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: note)
        let document = base.appendingPathComponent("drops.\(UUID().uuidString).discarded")
        try Data("not a staging folder".utf8).write(to: document)
        try Data("old".utf8).write(to: leftover.appendingPathComponent("a.jpg"))
        try fm.createDirectory(at: root.appendingPathComponent("from-a-crash"), withIntermediateDirectories: true)
        let queue = HvfFileDropQueue()
        let job = queue.begin(in: root)
        XCTAssertFalse(fm.fileExists(atPath: root.path), "an earlier run's drops folder is moved aside")
        try fm.createDirectory(at: job.staging, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: job.staging.appendingPathComponent("b.jpg"))
        queue.staged(job.id, summary(files: 1, bytes: 0), sent: true)
        queue.consume(.unknown("BVAGENT DROP done \(job.id) files=1 bytes=0"))
        XCTAssertFalse(fm.fileExists(atPath: job.staging.path))
        let deadline = Date().addingTimeInterval(5)
        let keep: Set = ["drops", unrelated.lastPathComponent, document.lastPathComponent]
        while !Set(try fm.contentsOfDirectory(atPath: base.path)).isSubset(of: keep), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: base.path)), keep)
        XCTAssertEqual(try Data(contentsOf: note), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: document), Data("not a staging folder".utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [])
    }

    func testSecondIdenticalCopyKeepsItsOwnCompletionNotice() async throws {
        let queue = HvfFileDropQueue()
        let root = scratch()
        let expected = HvfFileDropQueue.Notice(text: "Copied to the Windows desktop (1 file, 0 B).", failed: false)

        // Both drops finish on the main actor before the first dismissal runs.
        for duration: TimeInterval in [0, 8] {
            queue.finishedNoticeSeconds = duration
            let job = queue.begin(in: root)
            queue.staged(job.id, summary(files: 1, bytes: 0), sent: true)
            queue.consume(.unknown("BVAGENT DROP done \(job.id) files=1 bytes=0"))
            XCTAssertEqual(queue.notice, expected)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(queue.notice, expected)
    }

    func testEmptyFolderDropReportsTheFoldersInsteadOfZeroFiles() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        for linux in [false, true] {
            let queue = HvfFileDropQueue()
            queue.linux = linux
            let job = queue.begin(in: root.appendingPathComponent("drops"))
            let staged = try HvfFileDropStaging.stage([source], into: job.staging, linux: linux)
            XCTAssertEqual(staged.files, 0)
            XCTAssertEqual(staged.folders, 2)
            queue.staged(job.id, staged, sent: true)
            queue.consume(.unknown(linux ? "BVQGA progress \(job.id)-files bytes=512"
                                         : "BVAGENT DROP start \(job.id) files=0 bytes=0 t=10"))
            let guest = linux ? "Linux" : "Windows"
            XCTAssertEqual(queue.notice?.text, "Copying to \(guest) · 2 folders…")
            queue.consume(linux ? .commandOutput(label: "BVQGA \(job.id)", body: "drop=0")
                                : .unknown("BVAGENT DROP done \(job.id) files=0 bytes=0 t=20"))
            XCTAssertEqual(queue.notice, .init(text: "Copied to the \(guest) desktop (2 folders).", failed: false))
        }
    }

    func testEmptyFileShowsZeroBytesDuringCopyAndAtCompletion() {
        let queue = HvfFileDropQueue()
        let job = queue.begin(in: scratch())
        queue.staged(job.id, summary(files: 1, bytes: 0), sent: true)

        queue.consume(.unknown("BVAGENT DROP start \(job.id) files=1 bytes=0 t=10"))
        XCTAssertEqual(queue.notice?.text, "Copying to Windows · 0 of 1 file · 0 B / 0 B")
        queue.consume(.unknown("BVAGENT DROP done \(job.id) files=1 bytes=0 t=20"))
        XCTAssertEqual(queue.notice?.text, "Copied to the Windows desktop (1 file, 0 B).")
    }

    func testLaterDropThatStagesFirstShowsItsProgressUntilItFinishes() {
        let queue = HvfFileDropQueue(), root = scratch()
        let first = queue.begin(in: root)
        let second = queue.begin(in: root)
        queue.staged(second.id, summary(files: 2, bytes: 0), sent: true)
        XCTAssertEqual(queue.notice?.text, "Starting the copy to Windows… · 1 queued")
        queue.consume(.unknown("BVAGENT DROP progress \(second.id) files=1/2 bytes=0/0"))
        let progress = "Copying to Windows · 1 of 2 files · 0 B / 0 B · 1 queued"
        XCTAssertEqual(queue.notice?.text, progress)

        queue.staged(first.id, summary(files: 1, bytes: 0), sent: true)
        XCTAssertEqual(queue.notice?.text, progress)
        queue.consume(.unknown("BVAGENT DROP done \(second.id) files=2 bytes=0"))
        XCTAssertEqual(queue.notice?.text, "Starting the copy to Windows…")
    }

    func testASecondDropWaitsBehindTheFirstAndEachFailureSaysWhy() {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = HvfFileDropQueue()
        let first = queue.begin(in: root)
        let second = queue.begin(in: root)
        queue.staged(first.id, summary(files: 1, bytes: 10), sent: true)
        queue.staged(second.id, summary(files: 1, bytes: 10), sent: true)
        queue.consume(.unknown("BVAGENT DROP start \(first.id) files=1 bytes=10 t=1"))
        XCTAssertEqual(queue.notice?.text.hasSuffix(" · 1 queued"), true)
        queue.consume(.unknown("BVAGENT DROP start \(second.id) files=1 bytes=10 t=2 extra"))
        queue.consume(.unknown("BVAGENT DROP failed \(first.id) agent-too-old files=0/1 bytes=0/10 t=3"))
        XCTAssertEqual(queue.notice?.text.hasPrefix("Copying to Windows · 0 of 1 file"), true)
        queue.consume(.unknown("BVAGENT DROP failed \(second.id) guest-error bad-name files=0/1 bytes=0/10 t=4"))
        let failure = HvfFileDropQueue.failureText("guest-error")
            + "\nAn earlier transfer needs attention. " + HvfFileDropQueue.failureText("agent-too-old")
        XCTAssertEqual(queue.notice, .init(text: failure, failed: true))
    }

    /// A drop on the display carries its guest point to the runtime, a drop staged while Windows started keeps
    /// it, and the notice says where the items went: into the window there, or onto the desktop.
    func testADropOnTheDisplayCarriesItsPointAndSaysWhereTheItemsWent() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = session(root: root)
        session.connectionState = .connected(host: "WIN")
        let item = root.appendingPathComponent("notes.txt")
        try Data().write(to: item)
        func lastLine() throws -> [Substring] {
            let ctl = try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8)
            return try XCTUnwrap(ctl.split(separator: "\n").last).split(separator: " ")
        }

        // Staged before the agent's service started: the point goes out with it at SERVICE start.
        await session.copyDroppedFiles([item], at: HvfGuestPixel(x: 640, y: 400))?.value
        session.serviceStarted = true
        session.sendDropsWaitingForWindows()
        let first = try lastLine()
        XCTAssertEqual(first.first, "BVDROP")
        XCTAssertEqual(first.last, "at=640,400")
        session.append(.unknown("BVAGENT DROP done \(first[1]) files=1 bytes=0 placed=move"))
        XCTAssertEqual(session.fileDrops.notice, .init(text: "Dropped into Windows (1 file, 0 B).", failed: false))

        // Nothing accepted the drop at that point: the desktop is the normal destination.
        await session.copyDroppedFiles([item], at: HvfGuestPixel(x: 0, y: 799))?.value
        let second = try lastLine()
        XCTAssertEqual(second.last, "at=0,799")
        session.append(.unknown("BVAGENT DROP done \(second[1]) files=1 bytes=0 placed=none"))
        XCTAssertEqual(session.fileDrops.notice, .init(text: "Copied to the Windows desktop (1 file, 0 B).", failed: false))

        // Finder's Open With has no point.
        await session.copyDroppedFiles([item], open: true)?.value
        XCTAssertEqual(try lastLine().last, "open")
    }

    func testEarlierCopyFinishingDoesNotHideARefusedLinuxDrop() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = session(root: root)
        session.config.linuxGuest = true
        session.connectionState = .connected(host: "Linux")
        session.handle(.unknown("BVQGA ready"))
        let first = root.appendingPathComponent("first.txt")
        let second = root.appendingPathComponent("second.txt")
        try Data().write(to: first)
        try Data().write(to: second)
        let copy = try XCTUnwrap(session.copySelectedFiles([first], boot: session.guestBoot))
        await copy.value
        let ctl = try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8)
        let line = try XCTUnwrap(ctl.split(separator: "\n").last)
        let id = try XCTUnwrap(line.split(separator: " ").dropFirst(2).first)

        session.handle(.unknown("BVQGA lost"))
        XCTAssertNil(session.copyDroppedFiles([second]))
        XCTAssertEqual(session.fileDrops.notice?.failed, true)
        session.handle(.unknown("BVQGA ready"))
        session.handle(.unknown("BVQGA progress \(id)-files bytes=10240"))
        session.handle(.commandOutput(label: "BVQGA \(id)", body: "drop=0"))
        let notice = try XCTUnwrap(session.fileDrops.notice)
        XCTAssertTrue(notice.failed, notice.text)
        XCTAssertTrue(notice.text.contains("Copied to the Linux desktop"), notice.text)
        XCTAssertTrue(notice.text.contains("“second.txt” wasn’t copied"), notice.text)
        XCTAssertEqual(try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8), ctl)
    }

    func testDismissingARefusedDropRestoresTheRunningCopy() {
        let queue = HvfFileDropQueue()
        queue.linux = true
        let job = queue.begin(in: scratch())
        queue.staged(job.id, summary(files: 1, bytes: 0), sent: true)
        let progress = queue.notice
        queue.refuse(HvfLinuxFileDrop.noAgent, itemName: "refused.txt")
        queue.dismiss()
        XCTAssertEqual(queue.notice, progress)
        queue.consume(.commandOutput(label: "BVQGA \(job.id)", body: "drop=0"))
        XCTAssertEqual(queue.notice, .init(text: "Copied to the Linux desktop (1 file, 0 B).", failed: false))
    }

    func testQueuedLinuxPartialCopyKeepsItsRetryAdviceAfterAnAgentFailure() throws {
        let root = scratch(), session = session(root: root)
        session.config.linuxGuest = true
        let queue = session.fileDrops
        queue.linux = true
        let jobs = ["First", "Photos", "Last"].map { queue.begin(in: root, itemName: $0) }
        for job in jobs { queue.staged(job.id, summary(files: 2, bytes: 10), sent: true) }
        for event in BvAgentEvent.parse(lines: [
            "BVQGA failed \(jobs[0].id): the agent stopped answering; the request may have run",
            "BVAGENT CMD BVQGA \(jobs[1].id) exit=3", "| drop=3", "| ", "BVAGENT END BVQGA \(jobs[1].id)",
            "BVAGENT CMD BVQGA \(jobs[2].id) exit=0", "| drop=0", "| ", "BVAGENT END BVQGA \(jobs[2].id)"
        ]) { session.handle(event) }

        let notice = try XCTUnwrap(queue.notice)
        XCTAssertTrue(notice.failed)
        XCTAssertTrue(notice.text.contains(HvfLinuxFileDrop.unconfirmed), notice.text)
        XCTAssertTrue(notice.text.contains("Photos") && notice.text.contains("copy only the missing files"), notice.text)
        XCTAssertTrue(notice.text.contains("Copied to the Linux desktop"), notice.text)
    }

    func testQueuedLinuxCopiesKeepEachFallbackFolder() throws {
        let queue = HvfFileDropQueue(), root = scratch().appendingPathComponent("staging")
        queue.linux = true
        let jobs = (1...3).map { queue.begin(in: root, itemName: "Report \($0)") }
        for job in jobs { queue.staged(job.id, summary(files: 1, bytes: 0), sent: true) }
        for (job, code) in zip(jobs, [11, 12, 11]) {
            queue.consume(.commandOutput(label: "BVQGA \(job.id)", body: "drop=\(code)"))
        }
        let notice = try XCTUnwrap(queue.notice)
        XCTAssertTrue(notice.failed)
        for job in jobs { XCTAssertTrue(notice.text.contains("/var/tmp/bridgevm/\(job.id.prefix(8))")) }
        XCTAssertTrue(notice.text.contains("Only root"))
    }

    func testQueuedSuccessKeepsTheEarlierDestinationAndSkippedItems() throws {
        for linux in [false, true] {
            let queue = HvfFileDropQueue(), root = scratch().appendingPathComponent("staging")
            queue.linux = linux
            let first = queue.begin(in: root, itemName: "Batch", at: HvfGuestPixel(x: 42, y: 86))
            let second = queue.begin(in: root, at: HvfGuestPixel(x: 50, y: 100))
            queue.staged(first.id, summary(files: 1, bytes: 0, skipped: 1), sent: true)
            queue.staged(second.id, summary(files: 1, bytes: 0), sent: true)
            if linux {
                queue.consume(.commandOutput(label: "BVQGA \(first.id)", body: "drop=0"))
                queue.consume(.commandOutput(label: "BVQGA \(second.id)", body: "drop=10"))
            } else {
                queue.consume(.unknown("BVAGENT DROP done \(first.id) files=1 bytes=0 placed=none"))
                queue.consume(.unknown("BVAGENT DROP done \(second.id) files=1 bytes=0 placed=copy"))
            }
            let notice = try XCTUnwrap(queue.notice)
            XCTAssertTrue(notice.failed)
            XCTAssertTrue(notice.text.hasPrefix(linux ? "Copied to your home folder in Linux" : "Dropped into Windows"))
            XCTAssertTrue(notice.text.contains(linux ? "Copied to the Linux desktop" : "Copied to the Windows desktop"))
            XCTAssertTrue(notice.text.contains("Skipped 1 unsupported item"))
        }
    }

    func testACompletedCopyWhoseWindowDropFailedSurvivesAQueuedSuccess() throws {
        let queue = HvfFileDropQueue(), root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let point = HvfGuestPixel(x: 42, y: 86)
        let first = queue.begin(in: root, itemName: "보고서.txt", at: point)
        let second = queue.begin(in: root, at: point)
        for job in [first, second] { queue.staged(job.id, summary(files: 1, bytes: 0), sent: true) }
        queue.consume(.unknown("BVAGENT DROP done \(first.id) files=1 bytes=0 placed=failed"))
        queue.consume(.unknown("BVAGENT DROP done \(second.id) files=1 bytes=0 placed=move"))
        let notice = try XCTUnwrap(queue.notice)
        XCTAssertTrue(notice.failed)
        XCTAssertTrue(notice.text.contains("보고서.txt"))
        XCTAssertTrue(notice.text.contains("Copied to the Windows desktop (1 file, 0 B)."))
        XCTAssertTrue(notice.text.contains("couldn’t drop"))
        queue.dismiss()
        XCTAssertNil(queue.notice)
    }

    func testQueuedSuccessReportsEarlierFailedFileAndNextCopyStartsFresh() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = session(root: root)
        session.serviceStarted = true
        session.connectionState = .connected(host: "WIN")
        func submit(_ name: String) async throws -> String {
            let item = root.appendingPathComponent(name)
            try Data().write(to: item)
            let staging = try XCTUnwrap(session.copyDroppedFiles([item]))
            await staging.value
            let ctl = try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8)
            let line = try XCTUnwrap(ctl.split(separator: "\n").last)
            let fields = line.split(separator: " ")
            XCTAssertEqual(fields.first, "BVDROP")
            return String(try XCTUnwrap(fields.dropFirst().first))
        }

        let first = try await submit("보고서.txt")
        let second = try await submit("notes.txt")
        session.append(.unknown("BVAGENT DROP failed \(first) guest-error files=0/1 bytes=0/0"))
        session.append(.unknown("BVAGENT DROP start \(second) files=1 bytes=0"))
        XCTAssertEqual(session.fileDrops.notice?.text, "Copying to Windows · 0 of 1 file · 0 B / 0 B")
        session.append(.unknown("BVAGENT DROP done \(second) files=1 bytes=0"))
        let copied = "Copied to the Windows desktop (1 file, 0 B)."
        let earlier = "The earlier transfer of “보고서.txt” needs attention. " + HvfFileDropQueue.failureText("guest-error")
        XCTAssertEqual(session.fileDrops.notice, .init(text: copied + "\n" + earlier, failed: true))

        let independent = try await submit("next.txt")
        session.append(.unknown("BVAGENT DROP done \(independent) files=1 bytes=0"))
        XCTAssertEqual(session.fileDrops.notice, .init(text: copied, failed: false))
    }

    func testMissingCopyReceiptAsksToCheckForFilesBeforeRetrying() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        for reason in ["stalled", "agent-restarted"] {
            let queue = HvfFileDropQueue()
            let job = queue.begin(in: root)
            queue.staged(job.id, summary(files: 1, bytes: 10), sent: true)
            queue.consume(.unknown("BVAGENT DROP failed \(job.id) \(reason) files=0/1 bytes=10/10"))
            let notice = try XCTUnwrap(queue.notice)
            XCTAssertTrue(notice.failed)
            XCTAssertTrue(notice.text.contains("Check for the files in Windows before you try again."), notice.text)
        }
    }

    func testGuestRestartKeepsTheConfirmedFileCountEvenWhenAllBytesWereSent() {
        let queue = HvfFileDropQueue()
        let job = queue.begin(in: scratch())
        queue.staged(job.id, summary(files: 2, bytes: 10), sent: true)
        queue.consume(.unknown("BVAGENT DROP progress \(job.id) files=1/2 bytes=10/10"))
        queue.consume(.unknown(HvfGuestResetRecord.processRecreation))

        XCTAssertFalse(queue.isPending(job.id))
        XCTAssertEqual(queue.notice, .init(
            text: "Windows restarted. The last update confirmed 1 of 2 files. Check for the files in Windows before you try again.",
            failed: true))
    }

    func testAGuestRestartAbandonsDropsInFlightButNotOneStillStaging() {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = HvfFileDropQueue()
        let running = queue.begin(in: root)
        queue.staged(running.id, summary(files: 1, bytes: 10), sent: true)
        let staging = queue.begin(in: root)
        queue.consume(.unknown(HvfGuestResetRecord.processRecreation))
        XCTAssertEqual(queue.notice?.failed, true)
        XCTAssertEqual(queue.notice?.text.hasPrefix("Windows restarted"), true)
        queue.staged(staging.id, summary(files: 1, bytes: 10), sent: true)
        XCTAssertEqual(queue.notice?.text, "Starting the copy to Windows…")
    }

    /// The restart's notice gave way to the next drop's progress, and that drop's “Copied…” went by itself after
    /// 8 s: the copy the restart cut off was never reported again. It now stays in the final notice, as a
    /// failed copy does.
    func testADropLostToARestartIsStillReportedWhenTheNextOneFinishes() {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = HvfFileDropQueue()
        let lost = queue.begin(in: root, itemName: "report.docx")
        queue.staged(lost.id, summary(files: 1, bytes: 10), sent: true)
        queue.consume(.unknown("BVAGENT DROP start \(lost.id) files=1 bytes=10"))
        let next = queue.begin(in: root)
        queue.consume(.unknown(HvfGuestResetRecord.processRecreation))
        XCTAssertEqual(queue.notice?.text.hasPrefix("Windows restarted"), true)
        queue.waitForWindows(next.id, summary(files: 1, bytes: 10))
        queue.staged(next.id, summary(files: 1, bytes: 10), sent: true)
        queue.consume(.unknown("BVAGENT DROP done \(next.id) files=1 bytes=10"))
        XCTAssertEqual(queue.notice?.failed, true, "the lost copy keeps the notice up")
        XCTAssertEqual(queue.notice?.text.contains("“report.docx”"), true)
        XCTAssertEqual(queue.notice?.text.contains("Check for the files in Windows before you try again."), true)
    }

    /// Finder's Open With sends files to a VM that is still booting (HvfOpenFiles), and a drop can come
    /// before Guest Tools runs: the files are staged now and handed over at the agent's SERVICE start.
    func testADropWhileWindowsStartsIsSentWhenTheAgentServiceStarts() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root: root)
        session.connectionState = .booting
        let source = root.appendingPathComponent("source/a.txt")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: source)

        await session.copyDroppedFiles([source], open: true)?.value
        XCTAssertEqual(session.fileDrops.notice, .init(text: "The copy starts when Windows is ready…", failed: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.config.ctlFilePath))

        session.handle(.ready(host: "WIN", tMs: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.config.ctlFilePath), "the runtime reads it after SERVICE start")
        session.handle(.serviceStart(tMs: 2))
        let lines = try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8).split(separator: "\n")
        let drop = try XCTUnwrap(lines.first { $0.hasPrefix("BVDROP ") }).split(separator: " ").map(String.init)
        XCTAssertEqual(drop.count, 4)
        XCTAssertEqual(drop[3], "open")
        XCTAssertTrue(session.fileDrops.isPending(drop[1]))
        XCTAssertEqual(session.fileDrops.notice?.text, "Starting the copy to Windows…")
        session.handle(.serviceStart(tMs: 3))
        let again = try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8)
        XCTAssertEqual(again.components(separatedBy: "BVDROP ").count - 1, 1, "sent once")
    }

    /// A booting library VM with one source file, whose agent has not started on this boot.
    private func waitingSession(root: URL, clock: @escaping () -> TimeInterval) throws -> (HvfEngineSession, URL) {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("metadata"), withIntermediateDirectories: true)
        let session = session(root: root)
        let vm = VMConfig(name: "imported", displayName: "imported", backendKind: "hvf-engine",
            bundlePath: root.path, runnerPath: "", launchSpecPath: "", handoffPath: "",
            sshKeyPath: "", sshUser: "", leasesPath: "", guestName: "imported", displayWidth: 1280, displayHeight: 800)
        session.config.libraryContext = HvfLibraryLaunchContext(config: vm, rootURL: root)
        session.ownedStartNow = clock
        session.connectionState = .booting
        let source = root.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: source)
        return (session, source)
    }

    /// Nothing sends these drops without Guest Tools: “The copy starts when Windows is ready…” stayed up, with no
    /// close button, until the VM stopped and dropped them without a word.
    func testDropsEndWithAdviceOnceGuestToolsAreKnownToBeMissing() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        var now: TimeInterval = 1_000
        let (session, source) = try waitingSession(root: root, clock: { now })
        session.refreshAgentSilence()
        await session.copyDroppedFiles([source])?.value
        await session.copyDroppedFiles([source], open: true)?.value
        now += HvfAgentSilenceNotice.readyTimeout - 1
        session.refreshAgentSilence()
        XCTAssertEqual(session.fileDrops.waitingForWindows().count, 2, "Windows may still be starting")
        let preparing = session.copyDroppedFiles([source])
        now += 1
        session.refreshAgentSilence()
        XCTAssertEqual(session.agentSilenceNotice.shown, .missingTools)
        let advice = HvfFileDropQueue.Notice(
            text: "The files weren’t copied because Windows doesn’t have Guest Tools. Install Guest Tools, then copy the files again.",
            failed: true)
        XCTAssertEqual(session.fileDrops.notice, advice, "said once for all of them")
        await preparing?.value
        XCTAssertEqual(session.fileDrops.notice, advice, "also for one that was still being prepared")
        XCTAssertTrue(session.fileDrops.waitingForWindows().isEmpty)
        let drops = root.appendingPathComponent("metadata/drops").path
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: drops)) ?? [], [], "no staged copy is left")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))

        session.fileDrops.dismiss()
        session.refreshAgentSilence()
        XCTAssertNil(session.fileDrops.notice, "closed for good")
        XCTAssertNil(session.copyDroppedFiles([source]))
        XCTAssertEqual(session.fileDrops.notice, advice, "a new drop is refused with the same advice")

        // Guest Tools were installed: the next drop goes, also before the next poll clears the conclusion.
        session.handle(.ready(host: "WIN", tMs: 1))
        await session.copyDroppedFiles([source])?.value
        XCTAssertEqual(session.fileDrops.waitingForWindows().count, 1)
        session.refreshAgentSilence()
        session.handle(.serviceStart(tMs: 2))
        XCTAssertEqual(session.fileDrops.notice?.text, "Starting the copy to Windows…")
    }

    /// Guest Tools that ran here before start at sign-in, and a new install brings them with its first sign-in,
    /// which Windows' setup pages can put off past `firstConnectionTimeout`.
    func testDropsKeepWaitingWhileGuestToolsMayStillStart() async throws {
        for newInstall in [false, true] {
            let root = scratch()
            defer { try? FileManager.default.removeItem(at: root) }
            var now: TimeInterval = 1_000
            let (session, source) = try waitingSession(root: root, clock: { now })
            try Data().write(to: newInstall ? root.appendingPathComponent(HvfWindowsInstallRequest.doneFileName)
                                            : session.agentSeenMarker)
            session.refreshAgentSilence()
            await session.copyDroppedFiles([source])?.value
            now += HvfAgentSilenceNotice.firstConnectionTimeout
            session.refreshAgentSilence()
            XCTAssertEqual(session.agentSilenceNotice.shown, newInstall ? .missingToolsAfterInstall : .notConnected)
            await session.copyDroppedFiles([source])?.value
            XCTAssertEqual(session.fileDrops.waitingForWindows().count, 2)
            XCTAssertEqual(session.fileDrops.notice?.failed, false)
            session.handle(.serviceStart(tMs: 1))
            let sent = try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8)
            XCTAssertEqual(sent.components(separatedBy: "BVDROP ").count - 1, 2, "both go at sign-in")
        }
    }

    #if canImport(AppKit)
    func testFramebufferRefusesTheDragWhenWindowsIsNotRunning() {
        let root = scratch()
        let session = session(root: root)
        let surface = FBLayerView(session: session)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects([root.appendingPathComponent("example.txt") as NSURL]))

        XCTAssertFalse(surface.acceptFileDrop(from: pasteboard))
        XCTAssertEqual(session.fileDrops.notice, .init(text: HvfFileDropQueue.notRunningText, failed: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.config.ctlFilePath))
        session.fileDrops.dismiss()
        XCTAssertNil(session.fileDrops.notice, "a failed notice closes")
    }
    #endif

    func testAFileRemovedBeforeStagingIsNamedWithoutLosingTheOtherCopy() async throws {
        let root = scratch(), files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let session = session(root: root)
        session.connectionState = .booting
        let kept = root.appendingPathComponent("saved.txt"), gone = root.appendingPathComponent("removed.txt")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: kept)
        try Data().write(to: gone)
        let selected = [kept, gone]
        try files.removeItem(at: gone)
        await session.copyDroppedFiles(selected)?.value
        let job = try XCTUnwrap(session.fileDrops.waitingForWindows().first)
        XCTAssertEqual(try Data(contentsOf: job.staging.appendingPathComponent("saved.txt")), Data("kept".utf8))
        session.fileDrops.staged(job.id, job.summary, sent: true)
        session.fileDrops.consume(.unknown("BVAGENT DROP done \(job.id) files=1 bytes=4"))
        let notice = try XCTUnwrap(session.fileDrops.notice)
        XCTAssertTrue(notice.failed, notice.text)
        XCTAssertTrue(notice.text.contains("1 file") && notice.text.contains("removed.txt"), notice.text)
        XCTAssertEqual(try Data(contentsOf: kept), Data("kept".utf8))

        await session.copyDroppedFiles([gone])?.value
        let none = try XCTUnwrap(session.fileDrops.notice)
        XCTAssertTrue(none.failed && none.text.contains("removed.txt"), none.text)
        XCTAssertTrue(session.fileDrops.waitingForWindows().isEmpty)
    }

    func testADropIsStagedNextToTheControlFileAndHandedToTheRuntime() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root: root)
        session.serviceStarted = true
        session.connectionState = .connected(host: "WIN")
        let source = root.appendingPathComponent("source/CON.txt")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("con".utf8).write(to: source)

        await session.copyDroppedFiles([source])?.value

        let line = try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8)
        let fields = line.trimmingCharacters(in: .newlines).split(separator: " ").map(String.init)
        XCTAssertEqual(fields.count, 3)
        XCTAssertEqual(fields.first, "BVDROP")
        let staging = String(decoding: Data(base64Encoded: fields[2]) ?? Data(), as: UTF8.self)
        XCTAssertEqual(staging, root.appendingPathComponent("metadata/drops/\(fields[1])").path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: staging + "/_CON.txt")), Data("con".utf8))
        XCTAssertTrue(session.events.contains { $0.displayText.contains("staged: files=1 folders=0 bytes=3 cloned=1 copied=0 skipped=0") })
        XCTAssertEqual(session.fileDrops.notice?.text, "Starting the copy to Windows…")
    }

    /// A file from another volume is a full copy: 80 GB dropped with 50 GB free filled the VM's drive and paused it.
    func testACopyFromAnotherVolumeIsRefusedWhenTheDriveWouldFillButACloneNeedsNoSpace() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root: root)
        session.serviceStarted = true
        session.connectionState = .connected(host: "WIN")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let here = root.appendingPathComponent("here.txt")
        try Data("here".utf8).write(to: here)
        // Always on the Mac's read-only system volume.
        let other = URL(fileURLWithPath: "/System/Library/CoreServices/SystemVersion.plist")
        let size = Int64(try Data(contentsOf: other).count), margin = HvfFileDropStaging.margin
        func drops() -> Int {
            ((try? String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8)) ?? "").components(separatedBy: "BVDROP ").count - 1
        }
        session.freeSpace = { _ in margin + size - 1 }
        await session.copyDroppedFiles([here, other])?.value
        let missing = ByteCountFormatter.string(fromByteCount: 1, countStyle: .file) // in the Mac's language
        XCTAssertEqual(session.fileDrops.notice, .init(
            text: "The files weren’t copied because the drive that holds this VM needs \(missing) more free space.", failed: true))
        XCTAssertEqual(drops(), 0)
        let staged = root.appendingPathComponent("metadata/drops").path
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: staged)) ?? [], [])

        session.freeSpace = { _ in 0 }
        await session.copyDroppedFiles([here])?.value
        XCTAssertEqual(drops(), 1, "a clone")
        session.freeSpace = { _ in margin + size }
        await session.copyDroppedFiles([other])?.value
        XCTAssertEqual(drops(), 2)
    }

    /// Nothing is copied before the whole drop is known to fit; Linux's tar file is a full copy too.
    func testTheSpaceForAllFilesIsCheckedBeforeTheFirstCopy() throws {
        let root = scratch(), files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("Folder")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["a", "b"] { try Data(count: 100).write(to: folder.appendingPathComponent(name)) }
        let margin = HvfFileDropStaging.margin
        for (linux, clones, needed) in [(false, false, 200), (true, true, 200), (true, false, 400)] as [(Bool, Bool, Int64)] {
            let staging = root.appendingPathComponent("staging-\(linux)-\(clones)")
            let stage = { (free: Int64) in
                try HvfFileDropStaging.stage([folder], into: staging, linux: linux, free: free,
                                             clone: { clones && HvfFileDropStaging.cloneFile($0, $1) })
            }
            XCTAssertThrowsError(try stage(margin + needed - 1)) {
                XCTAssertEqual(($0 as? HvfFileDropStaging.NotEnoughSpace)?.missing, 1)
            }
            if !clones { XCTAssertEqual(try files.contentsOfDirectory(atPath: staging.appendingPathComponent("Folder").path), []) }
            try files.removeItem(at: staging)
            XCTAssertEqual(try stage(margin + needed).files, 2)
        }
        // Too large for Linux: counted, so its own message is shown, but never copied.
        let large = root.appendingPathComponent("large.bin"), staging = root.appendingPathComponent("large")
        XCTAssertTrue(files.createFile(atPath: large.path, contents: nil))
        XCTAssertEqual(truncate(large.path, HvfLinuxFileDrop.maxBytes + 1), 0)
        let summary = try HvfFileDropStaging.stage([large], into: staging, linux: true, free: 0, clone: { _, _ in false })
        XCTAssertEqual([Int64(summary.files), summary.bytes], [1, HvfLinuxFileDrop.maxBytes + 1])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: staging.path), [])
    }

    func testServiceStartingDuringSuspendDefersTheDropUntilAnUnsuccessfulSaveRunsOn() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, source) = try waitingSession(root: root, clock: { 1_000 })
        await session.copyDroppedFiles([source])?.value
        let job = try XCTUnwrap(session.fileDrops.waitingForWindows().first)
        session.handle(.unknown("BVSUSPEND saving"))
        session.handle(.ready(host: "WIN", tMs: 1))
        session.handle(.serviceStart(tMs: 2))
        func drops() -> [Substring] {
            let text = try? String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8)
            return (text ?? "").split(separator: "\n").filter { $0.hasPrefix("BVDROP ") }
        }
        XCTAssertEqual(drops(), [])
        XCTAssertEqual(session.fileDrops.waitingForWindows().first?.id, job.id)
        session.handle(.unknown("BVSUSPEND failed: disk full"))
        XCTAssertEqual(drops().count, 1)
        XCTAssertTrue(drops().first?.contains(job.id) == true)
    }

    func testADropWhileTheVMIsBeingSuspendedIsRefusedUntilItRunsOn() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = session(root: root)
        session.serviceStarted = true
        session.connectionState = .connected(host: "WIN")
        let source = root.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: source)

        session.handle(.unknown("BVSUSPEND saving"))
        XCTAssertNil(session.copyDroppedFiles([source]))
        XCTAssertEqual(session.fileDrops.notice, .init(
            text: "The files weren’t copied because Windows is being suspended. Copy them again after you resume it.", failed: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.config.ctlFilePath))

        session.handle(.unknown("BVSUSPEND failed: x"))
        await session.copyDroppedFiles([source])?.value
        XCTAssertTrue(try String(contentsOfFile: session.config.ctlFilePath, encoding: .utf8).contains("BVDROP "))
    }

    func testEachCopyIsWarnedAboutOnceBeforeASuspend() {
        let queue = HvfFileDropQueue(), root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        func warning() -> String? { queue.warningBeforeSuspend(paused: false) }
        XCTAssertNil(warning())
        let sent = queue.begin(in: root), waiting = queue.begin(in: root)
        queue.staged(sent.id, summary(files: 2, bytes: 2), sent: true)
        queue.waitForWindows(waiting.id, summary(files: 1, bytes: 1))
        XCTAssertEqual(warning()?.contains("still being copied"), true)
        queue.consume(.unknown("BVAGENT DROP progress \(sent.id) files=1/2 bytes=1/2"))
        XCTAssertNil(warning(), "the same copy, further along")

        queue.consume(.unknown("BVAGENT DROP done \(sent.id) files=2 bytes=2"))
        XCTAssertNil(warning(), "another copy's end changes nothing for the waiting one")
        queue.staged(waiting.id, summary(files: 1, bytes: 1), sent: true)
        XCTAssertEqual(warning()?.contains("incomplete files"), true, "it can now be cut short in Windows")
        XCTAssertNil(warning())

        _ = queue.begin(in: root)
        XCTAssertNotNil(warning(), "a new drop")
        queue.reset() // the VM stopped
        XCTAssertNil(warning())
        XCTAssertNil(queue.notice)
    }

    func testCopiesLeftByACrashGoWhenARunStartsButNotFromARunAlreadyInProgress() throws {
        let root = scratch(), files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let session = session(root: root), metadata = root.appendingPathComponent("metadata")
        let left = ["drops/old", "drag-out/old"].map(metadata.appendingPathComponent)
        for folder in left {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("partial".utf8).write(to: folder.appendingPathComponent("a.bin"))
        }
        session.attachedToExistingProcess = true
        session.clearLeftoverCopies()
        XCTAssertEqual(left.map { files.fileExists(atPath: $0.path) }, [true, true])
        session.attachedToExistingProcess = false
        session.clearLeftoverCopies()
        XCTAssertEqual(left.map { files.fileExists(atPath: $0.path) }, [false, false])
    }

    func testAStagingThatFinishesAfterTheVMStoppedIsDiscarded() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root: root)
        session.serviceStarted = true
        session.connectionState = .connected(host: "WIN")
        let source = root.appendingPathComponent("source/a.txt")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: source)

        let staging = session.copyDroppedFiles([source])
        session.fileDrops.reset() // the VM stopped before staging finished
        await staging?.value

        XCTAssertFalse(FileManager.default.fileExists(atPath: session.config.ctlFilePath))
        let drops = root.appendingPathComponent("metadata/drops").path
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: drops)) ?? [], [])
    }
}
