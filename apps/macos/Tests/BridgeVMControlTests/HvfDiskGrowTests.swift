import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// Growing a stopped VM's disk and extending C: at the next agent start (HvfDiskGrow.swift).
@MainActor
final class HvfDiskGrowTests: XCTestCase {
    private let gib = HvfDiskGrow.bytesPerGiB

    /// Whole GiB at least 1 GiB above the current size (the extend acts only on more than 1000 MiB),
    /// up to the volume's free space minus the 10 GiB margin.
    func testSizesAreWholeGiBAboveTheCurrentSizeThatLeaveTheMarginFree() {
        XCTAssertEqual(HvfDiskGrow.sizeRange(currentBytes: 64 * gib, availableBytes: 100 * gib), 65...154)
        XCTAssertEqual(HvfDiskGrow.sizeRange(currentBytes: 64 * gib + 512, availableBytes: 13 * gib), 66...67)
        XCTAssertNil(HvfDiskGrow.sizeRange(currentBytes: 64 * gib + 512, availableBytes: 11 * gib),
                     "only 65 GiB fits, and it gains less than 1 GiB")
        XCTAssertNil(HvfDiskGrow.sizeRange(currentBytes: 64 * gib, availableBytes: 11 * gib - 1))
        XCTAssertNil(HvfDiskGrow.sizeRange(currentBytes: 64 * gib, availableBytes: 0))
        XCTAssertEqual(HvfDiskGrow.sizeRange(currentBytes: 64 * gib, availableBytes: .max)?.upperBound,
                       Int(UInt64(Int64.max) / gib), "ftruncate's off_t bounds the size")
        XCTAssertEqual(HvfDiskGrow.gibText(72 * gib), "72 GiB")
        XCTAssertEqual(HvfDiskGrow.gibText(gib * 3 / 2), "1.5 GiB")
    }

    func testUnreadableFreeSpaceDoesNotReportAFullDrive() {
        let locale = Locale(identifier: "en_US")
        let unknown = HvfDiskSizeSetting.Capacity(currentBytes: 64 * gib, availableBytes: nil)
        XCTAssertNil(unknown.range)
        XCTAssertTrue(unknown.hint(locale: locale).contains("Couldn’t check free space"))
        let full = HvfDiskSizeSetting.Capacity(currentBytes: 64 * gib, availableBytes: 0)
        XCTAssertNil(full.range)
        XCTAssertTrue(full.hint(locale: locale).contains("free up"))
    }

    func testOpenDiskSettingRemeasuresWhenSettingsBecomesKey() async throws {
        let fixture = try LibraryMoveSelectionAssets()
        let saved = try fixture.configuration("work", kind: "hvf-engine")
        let config = try XCTUnwrap(HvfEngineConfig.libraryVM(saved, rootURL: fixture.libraryRoot))
        let session = HvfEngineSession(config: config, repoRoot: fixture.repository, processIsRunning: { _ in false })
        let disk = URL(fileURLWithPath: session.config.targetDiskPath)
        let file = try FileHandle(forWritingTo: disk)
        try file.truncate(atOffset: 4 * gib)
        try file.close()
        let row = HvfDiskSizeSetting(session: session, config: session.config, freeSpace: { _ in 20 << 30 })
        let host = NSHostingView(rootView: row.environment(\.controlActiveState, .inactive))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 180),
                              styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        func waitForTarget(_ target: String) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                if session.diskGrowNotice == nil,
                   FirstRunOptionalRecoveryFixture.fields(host).first?.stringValue == target { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Expected a suggested size of \(target) GiB")
        }
        try await waitForTarget("5")
        // An external restore selects a smaller disk behind the unchanged logical path.
        let folder = disk.deletingLastPathComponent().appendingPathComponent(LibraryDiskUsage.managedPairName + "/current")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.appendingPathComponent("disk.raw"))
        host.rootView = row.environment(\.controlActiveState, .key)
        try await waitForTarget("2")
        let field = try XCTUnwrap(FirstRunOptionalRecoveryFixture.fields(host).first)
        FirstRunOptionalRecoveryFixture.edit(field, to: "7")
        host.rootView = row.environment(\.controlActiveState, .inactive)
        await FirstRunOptionalRecoveryFixture.settle(host)
        session.diskGrowNoticeBytes = 1
        session.diskGrowNotice = "Previous disk"
        let updated = try FileHandle(forWritingTo: folder.appendingPathComponent("disk.raw"))
        try updated.truncate(atOffset: 3 * gib)
        try updated.close()
        host.rootView = row.environment(\.controlActiveState, .key)
        try await waitForTarget("7")
        host.rootView = row.environment(\.controlActiveState, .inactive)
        await FirstRunOptionalRecoveryFixture.settle(host)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("disk.raw"))
        host.rootView = row.environment(\.controlActiveState, .key)
        for _ in 0..<100 where !FirstRunOptionalRecoveryFixture.fields(host).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(FirstRunOptionalRecoveryFixture.fields(host).isEmpty, "A missing disk cannot keep the old expansion controls")
    }

    func testRestoredDiskSuggestsItsNewMinimumWithoutReplacingAnExplicitTarget() {
        let locale = Locale(identifier: "de_DE")
        let before = HvfDiskSizeSetting.targetText(nil, in: 1000...1200, locale: locale)
        XCTAssertEqual(before, "1.000")
        XCTAssertEqual(HvfDiskSizeSetting.targetText(nil, in: 2...1200, locale: locale), "2")
        XCTAssertEqual(HvfDiskSizeSetting.targetText(before, in: 2...1200, locale: locale), "1.000")
        XCTAssertEqual(HvfDiskSizeSetting.targetText("", in: 2...1200, locale: locale), "")
    }

    func testDiskEntryRequiresAWholeLocalizedSizeInTheOfferedRange() {
        let range = 65...1200
        let locale = Locale(identifier: "en_US")
        for invalid in ["64", "", "65.9", "72 GiB", "1e3", "1201"] {
            XCTAssertNil(HvfDiskSizeSetting.targetSize(invalid, in: range, locale: locale), invalid)
        }
        XCTAssertEqual(HvfDiskSizeSetting.targetSize("65", in: range, locale: locale), 65)
        XCTAssertEqual(HvfDiskSizeSetting.targetSize("1,000", in: range, locale: locale), 1000)
        XCTAssertEqual(HvfDiskSizeSetting.targetSize("1.000", in: range, locale: Locale(identifier: "de_DE")), 1000)
    }

    /// One agent line under cmd.exe's limit that extends C: to the largest size Windows supports.
    func testTheExtendCommandIsOneAgentLineThatExtendsCToItsLargestSize() throws {
        let command = HvfDiskGrow.extendCommand
        XCTAssertEqual(try HvfGuestCommand.normalizeShell(command).get(), command)
        XCTAssertTrue(command.utf8.count <= HvfClipboardPaste.maximumCommandCharacters, "\(command.utf8.count)")
        let encoded = try XCTUnwrap(command.components(separatedBy: "-EncodedCommand ").last)
        let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
        let script = try XCTUnwrap(String(data: bytes, encoding: .utf16LittleEndian))
        XCTAssertTrue(script.contains("$max = (Get-PartitionSupportedSize -DriveLetter C).SizeMax"), script)
        XCTAssertTrue(script.contains("Resize-Partition -DriveLetter C -Size $max"), script)
        XCTAssertTrue(script.contains("if ($max -le $size + 1000MB) {"), "idempotent: \(script)")
        XCTAssertTrue(script.contains("LargestFreeExtent -gt 1GB) { 'BVDISK result=blocked"), "a partition after C: \(script)")
        for result in ["extended", "already", "blocked", "failed"] {
            XCTAssertTrue(script.contains("'BVDISK result=\(result) "), result)
        }
    }

    func testTheGuestReportBecomesAShortNotice() {
        XCTAssertEqual(HvfDiskGrow.outcome(reply: "noise\r\nBVDISK result=extended size=77309411328\r\n"),
                       .extended(bytes: 77_309_411_328))
        XCTAssertEqual(HvfDiskGrow.outcome(reply: "BVDISK result=already size=68412243968"),
                       .already(bytes: 68_412_243_968))
        XCTAssertEqual(HvfDiskGrow.outcome(reply: "BVDISK result=blocked size=68412243968"), .blocked(bytes: 68_412_243_968))
        XCTAssertTrue(HvfDiskGrow.Outcome.blocked(bytes: nil).notice.contains("unallocated"),
                      "not 'already uses all available disk space' when the space is there but C: cannot reach it")
        XCTAssertEqual(HvfDiskGrow.outcome(reply: "BVDISK result=failed detail=Size Not Supported"),
                       .failed(detail: "Size Not Supported"))
        XCTAssertNil(HvfDiskGrow.outcome(reply: "HVF 게스트 명령 응답 시간 초과"))
        XCTAssertEqual(HvfDiskGrow.Outcome.extended(bytes: 72 * gib).notice,
                       "Extended the C: drive to use the larger disk (72 GiB).")
        XCTAssertEqual(HvfDiskGrow.Outcome.failed(detail: "Size Not Supported").notice,
                       "Couldn’t extend the C: drive automatically (Size Not Supported). Open Disk Management in Windows and extend the C: volume.")
        XCTAssertTrue(HvfDiskGrow.pendingNote.contains("Disk Management"), "the fallback when no agent reports")
    }

    /// Every agent start of a VM the app grew runs the (idempotent) extend; the flag stays. A reply
    /// without a report changes nothing, a report shows its notice.
    func testEveryAgentStartOfAGrownVMChecksAndTheFlagStays() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let session = try XCTUnwrap(fixture.library(probe: probe).hvfRuntimeDetailSession(for: saved))
        let flag = try XCTUnwrap(HvfDiskGrow.grownFlag(config: session.config))
        XCTAssertEqual(flag.path, saved.bundlePath + "/metadata/disk-grown")
        var sent: [String] = []
        var reply = "HVF 게스트 명령 응답 시간 초과"
        let runner: HvfDisplayDriverInstall.Runner = { command, _ in
            sent.append(command)
            return (reply, -1)
        }

        XCTAssertNil(session.extendGrownDisk(runner: runner), "never grown, no command")
        try Data("0\n".utf8).write(to: flag)
        await session.extendGrownDisk(runner: runner)?.value
        XCTAssertEqual(sent, [HvfDiskGrow.extendCommand])
        XCTAssertNil(session.diskGrowNotice, "no report yet")

        reply = "BVDISK result=extended size=\(72 * gib)\n"
        await session.extendGrownDisk(runner: runner)?.value
        XCTAssertEqual(session.diskGrowNotice, HvfDiskGrow.Outcome.extended(bytes: 72 * gib).notice)
        reply = "BVDISK result=already size=\(72 * gib)\n"
        await session.extendGrownDisk(runner: runner)?.value
        XCTAssertEqual(session.diskGrowNotice, HvfDiskGrow.Outcome.already(bytes: 72 * gib).notice)
        XCTAssertEqual(sent.count, 3, "one check per agent start")
        XCTAssertEqual(try String(contentsOf: flag, encoding: .utf8), "0\n", "the flag stays")
    }

    /// A VM imported before 0.2 with a disk under 64 GiB has only the old import marker, which
    /// nothing read: its next agent start extends C: like a grown VM's, and the marker is gone.
    func testTheOldImportMarkerExtendsCAtTheNextAgentStart() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let session = try XCTUnwrap(fixture.library(probe: probe).hvfRuntimeDetailSession(for: saved))
        let legacy = URL(fileURLWithPath: saved.bundlePath + "/metadata/hvf-grow-pending")
        try Data("68719476736\n".utf8).write(to: legacy)
        var sent: [String] = []
        let runner: HvfDisplayDriverInstall.Runner = { command, _ in
            sent.append(command)
            return ("BVDISK result=extended size=\(64 * self.gib)\n", 0)
        }

        await session.extendGrownDisk(runner: runner)?.value

        XCTAssertEqual(sent, [HvfDiskGrow.extendCommand])
        XCTAssertEqual(session.diskGrowNotice, HvfDiskGrow.Outcome.extended(bytes: 64 * gib).notice)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        let flag = try XCTUnwrap(HvfDiskGrow.grownFlag(config: session.config))
        XCTAssertEqual(try String(contentsOf: flag, encoding: .utf8), "0\n")
    }

    /// Grow, boot (C: extends), then restore a snapshot taken before that boot: the restore brings
    /// back disk and vars only, so the grown disk has an unextended C: again, and the next agent
    /// start extends it. (Before, the extend removed the marker and nothing ran again.)
    func testAnUnextendedCFromARestoredSnapshotIsExtendedAtTheNextStart() async throws {
        let fixture = try HvfOwnedRuntimeFixture(readyForLaunch: false)
        defer { fixture.clean() }
        let session = try grownBundleSession(fixture)
        let plan = try XCTUnwrap(HvfDiskGrow.plan(config: session.config, repoRoot: session.repoRoot))
        await session.growDisk(plan, from: 512, toGiB: 72)?.value
        var sent = 0
        let extended: HvfDisplayDriverInstall.Runner = { _, _ in
            sent += 1
            return ("BVDISK result=extended size=\(72 * self.gib)\n", 0)
        }
        await session.extendGrownDisk(runner: extended)?.value  // the boot after the grow
        XCTAssertEqual(sent, 1)
        // The restored snapshot's C: is unextended; the agent's report says so by extending again.
        await session.extendGrownDisk(runner: extended)?.value
        XCTAssertEqual(sent, 2, "the restored, unextended C: is extended at the next start")
        XCTAssertEqual(session.diskGrowNotice, HvfDiskGrow.Outcome.extended(bytes: 72 * gib).notice)
    }

    func testTemporaryCDoesNotSpendOrResetThePermanentDisksRetries() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        var saved = f.config()
        saved.rollbackEnabled = true
        f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let flag = try XCTUnwrap(HvfDiskGrow.grownFlag(config: session.config))
        try Data("2\n".utf8).write(to: flag)
        for result in ["failed detail=busy", "blocked", "already", "extended size=77309411328"] {
            let check = try XCTUnwrap(session.extendGrownDisk(runner: { _, _ in ("BVDISK result=\(result)", 0) }))
            await check.value
            XCTAssertEqual(try String(contentsOf: flag, encoding: .utf8), "2\n")
            XCTAssertTrue(session.diskGrowNotice?.contains("temporary") == true)
        }
        XCTAssertTrue(session.applyRollbackToggle(false) == (false, nil))
        XCTAssertTrue(session.diskGrowNotice?.contains("discarded at shutdown") == true)
        await session.extendGrownDisk(runner: { _, _ in ("BVDISK result=extended size=77309411328", 0) })?.value
        XCTAssertEqual(HvfDiskGrow.failedAttempts(flag), 0)
        XCTAssertEqual(session.diskGrowNotice, HvfDiskGrow.Outcome.extended(bytes: 72 * gib).notice)
    }

    func testReopenedCappedExtensionStillExplainsManualRecovery() throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let flag = URL(fileURLWithPath: saved.bundlePath).appendingPathComponent(HvfDiskGrow.grownName)
        try Data("3\n".utf8).write(to: flag)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertNil(session.extendGrownDisk(runner: { _, _ in XCTFail("no fourth attempt"); return ("", 1) }))
        XCTAssertTrue(session.diskGrowNotice?.contains("Disk Management") == true)
        XCTAssertEqual(HvfDiskGrow.failedAttempts(flag), 3)
    }

    /// Failed reports are retried at the next starts; the third in a row stops the check with the
    /// Disk Management notice until the next grow.
    func testAFailedExtendIsRetriedAtTheNextStartsUpToThreeTimes() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let session = try XCTUnwrap(fixture.library(probe: probe).hvfRuntimeDetailSession(for: saved))
        let flag = try XCTUnwrap(HvfDiskGrow.grownFlag(config: session.config))
        try Data("0\n".utf8).write(to: flag)
        var sent = 0
        let failed: HvfDisplayDriverInstall.Runner = { _, _ in
            sent += 1
            return ("BVDISK result=failed detail=The disk is not ready\n", 0)
        }
        for _ in 1...2 {
            await session.extendGrownDisk(runner: failed)?.value
            XCTAssertEqual(session.diskGrowNotice,
                           "Couldn’t extend the C: drive automatically (The disk is not ready). BridgeVM will try again the next time Windows starts.")
        }
        await session.extendGrownDisk(runner: failed)?.value
        XCTAssertEqual(session.diskGrowNotice,
                       "Couldn’t extend the C: drive automatically (The disk is not ready). Open Disk Management in Windows and extend the C: volume.")
        XCTAssertNil(session.extendGrownDisk(runner: failed), "no fourth attempt")
        XCTAssertEqual(sent, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: flag.path), "the flag is never removed")
        try Data("0\n".utf8).write(to: flag)  // what the next grow writes
        await session.extendGrownDisk(runner: failed)?.value
        XCTAssertEqual(sent, 4, "a new grow checks again")
    }

    /// A blocked C: (a partition after it) and the last failed try also show over the VM display, once:
    /// Settings was the only place that said the added space stayed unused.
    func testABlockedOrFinallyFailedExtendShowsOnceOverTheDisplay() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let flag = try XCTUnwrap(HvfDiskGrow.grownFlag(config: session.config))
        try Data("0\n".utf8).write(to: flag)
        let blocked: HvfDisplayDriverInstall.Runner = { _, _ in ("BVDISK result=blocked size=68412243968\n", 0) }
        await session.extendGrownDisk(runner: blocked)?.value
        XCTAssertEqual(session.diskExtendProblem, HvfDiskGrow.Outcome.blocked(bytes: nil).notice)
        XCTAssertTrue(session.diskExtendProblem?.contains("make a new drive from it in Disk Management") == true)
        session.diskExtendProblem = nil // dismissed
        await session.extendGrownDisk(runner: blocked)?.value
        XCTAssertNil(session.diskExtendProblem, "the next start checks again but does not show it again")
        XCTAssertEqual(session.diskGrowNotice, HvfDiskGrow.Outcome.blocked(bytes: nil).notice, "Settings still says it")

        try Data("0\n".utf8).write(to: flag) // a new grow
        let failed: HvfDisplayDriverInstall.Runner = { _, _ in ("BVDISK result=failed detail=busy\n", 0) }
        for _ in 1...2 {
            await session.extendGrownDisk(runner: failed)?.value
            XCTAssertNil(session.diskExtendProblem, "a try that is retried stays in Settings")
        }
        await session.extendGrownDisk(runner: failed)?.value
        XCTAssertEqual(session.diskExtendProblem, HvfDiskGrow.Outcome.failed(detail: "busy").notice)
        _ = library
    }

    /// A session booting a managed bundle under `fixture.root`, whose bundled helper reports any grow.
    private func grownBundleSession(_ fixture: HvfOwnedRuntimeFixture) throws -> HvfEngineSession {
        let bundle = fixture.root.appendingPathComponent("vm/bundle")
        let disk = bundle.appendingPathComponent("disks/hvf-target.raw"), vars = bundle.appendingPathComponent("metadata/hvf-vars.fd")
        let helper = fixture.root.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        for url in [disk, vars, helper] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data(count: 512)))
        }
        try Data("#!/bin/sh\necho \"disk_bytes $4\"\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        fixture.config.targetDiskPath = disk.path
        fixture.config.uefiVarsPath = vars.path
        return fixture.session()
    }

    func testRestoredDiskDoesNotReportTheOldCapacityWhenItsSelectedDiskIsMissing() throws {
        let fixture = try LibraryMoveSelectionAssets()
        let saved = try fixture.configuration("work", kind: "hvf-engine")
        let config = try XCTUnwrap(HvfEngineConfig.libraryVM(saved, rootURL: fixture.libraryRoot))
        let plan = try XCTUnwrap(HvfDiskGrow.plan(config: config, repoRoot: fixture.repository))
        let snapshot = fixture.root.appendingPathComponent("before.snapshot")
        try Data(count: 16384).write(to: plan.disk)
        _ = try HvfWindowsSnapshotCommand.invoke(plan.executable, ["create", plan.disk.path, plan.vars.path, snapshot.path, "work"])
        try Data(count: 32768).write(to: plan.disk)
        _ = try HvfWindowsSnapshotCommand.invoke(plan.executable, ["restore", snapshot.path, plan.disk.path, plan.vars.path])
        XCTAssertEqual(try HvfDiskGrow.currentBytes(plan), 16384)

        let folder = plan.disk.deletingLastPathComponent()
        let pair = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(".bridgevm-pair-") })
        let current = pair.appendingPathComponent("current")
        try FileManager.default.removeItem(at: current.appendingPathComponent("disk.raw"))
        XCTAssertNil(LibraryDiskUsage.read(saved))
        XCTAssertThrowsError(try HvfDiskGrow.currentBytes(plan), "Settings must not offer expansion from the 32768-byte placeholder")
        try FileManager.default.removeItem(at: current)
        XCTAssertThrowsError(try HvfDiskGrow.currentBytes(plan))
        try Data().write(to: pair.appendingPathComponent("original"))
        XCTAssertEqual(try HvfDiskGrow.currentBytes(plan), 32768, "An interrupted first restore can still select the original")
    }

    func testChangedStartingSizeRequiresAnotherConfirmationBeforeExpansion() async throws {
        let fixture = try HvfOwnedRuntimeFixture(readyForLaunch: false)
        defer { fixture.clean() }
        let session = try grownBundleSession(fixture)
        let plan = try XCTUnwrap(HvfDiskGrow.plan(config: session.config, repoRoot: session.repoRoot))
        try FileManager.default.removeItem(at: plan.executable)
        try FileManager.default.copyItem(at: HvfMediaImportTestSupport.helper, to: plan.executable)
        await session.growDisk(plan, from: 4 * gib, toGiB: 5)?.value
        XCTAssertEqual(session.diskGrowNotice, HvfDiskGrow.reviewSize)
        XCTAssertEqual(try HvfDiskGrow.currentBytes(plan), 512)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.grownFlag.path))
        await session.growDisk(plan, from: 512, toGiB: 2)?.value
        XCTAssertEqual(try HvfDiskGrow.currentBytes(plan), 2 * gib)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.grownFlag.path))
    }

    func testGrowthExplainsHowToKeepGuestChangesWhenShutdownDiscardsThem() async throws {
        for linux in [false, true] {
            let fixture = try LibraryMoveSelectionAssets()
            var saved = try fixture.configuration("work", kind: "hvf-engine")
            saved.bootMode = linux ? HvfLinuxGuest.bootMode : "windows-hvf"
            saved.rollbackEnabled = true
            let config = try XCTUnwrap(HvfEngineConfig.libraryVM(saved, rootURL: fixture.libraryRoot))
            let session = HvfEngineSession(config: config, repoRoot: fixture.repository, processIsRunning: { _ in false })
            let plan = try XCTUnwrap(HvfDiskGrow.plan(config: config, repoRoot: fixture.repository))
            try Data(count: 512).write(to: plan.disk)
            await session.growDisk(plan, from: 512, toGiB: 2)?.value
            XCTAssertEqual(try HvfDiskGrow.currentBytes(plan), 2 * gib)
            let notice = try XCTUnwrap(session.diskGrowNotice)
            XCTAssertTrue(notice.contains("Discard changes at shutdown"), notice)
            XCTAssertTrue(notice.contains(linux ? "file system in Linux" : "C:"), notice)
            XCTAssertFalse(notice.contains(linux ? "Windows" : "Linux"), notice)
        }
    }

    func testExpansionSucceededButTheWindowsExtensionMarkerCannotBeSaved() async throws {
        for linux in [false, true] {
            let f = try HvfOwnedRuntimeFixture(readyForLaunch: false)
            defer { f.clean() }
            let session = try grownBundleSession(f)
            session.config.linuxGuest = linux
            let plan = try XCTUnwrap(HvfDiskGrow.plan(config: session.config, repoRoot: session.repoRoot))
            // Simulate the helper completing a sparse expansion but an unavailable flag path.
            try FileManager.default.createDirectory(at: plan.grownFlag, withIntermediateDirectories: false)
            let script = "#!/bin/sh\necho grow >> \"$0.calls\"\n/usr/bin/truncate -s \"$4\" \"$2\" || exit 1\necho \"disk_bytes $4\"\n"
            try Data(script.utf8).write(to: plan.executable)
            await session.growDisk(plan, from: 512, toGiB: 1)?.value
            XCTAssertEqual(try HvfDiskGrow.currentBytes(plan), gib)
            XCTAssertEqual(try String(contentsOfFile: plan.executable.path + ".calls", encoding: .utf8), "grow\n")
            let notice = session.diskGrowNotice ?? ""
            XCTAssertTrue(notice.contains("Expanded the disk to 1 GiB"), notice)
            XCTAssertTrue(notice.contains(linux ? "in Linux" : "Disk Management"), notice)
            XCTAssertFalse(notice.contains("will extend"), notice)
            XCTAssertEqual(notice.contains("C:"), !linux)
            session.reconcileDiskGrowNotice(measured: gib, reported: session.diskGrowNoticeBytes)
            XCTAssertEqual(session.diskGrowNotice, notice)
            session.reconcileDiskGrowNotice(measured: gib / 2, reported: session.diskGrowNoticeBytes)
            XCTAssertNil(session.diskGrowNotice, "The restored disk no longer needs the expansion advice")
        }
    }

    /// The grow's message stays until the guest reports; each report then replaces it, a retried
    /// failure first and the extended result after it.
    func testTheGuestReportReplacesTheGrowMessage() async throws {
        let fixture = try HvfOwnedRuntimeFixture(readyForLaunch: false)
        defer { fixture.clean() }
        let session = try grownBundleSession(fixture)
        let plan = try XCTUnwrap(HvfDiskGrow.plan(config: session.config, repoRoot: session.repoRoot))

        await session.growDisk(plan, from: 512, toGiB: 72)?.value
        let grew = "Expanded the disk to 72 GiB. " + HvfDiskGrow.pendingNote
        XCTAssertEqual(session.diskGrowNotice, grew)
        XCTAssertEqual(session.diskGrowNoticeBytes, 72 * gib)
        session.reconcileDiskGrowNotice(measured: 64 * gib, reported: nil)
        XCTAssertEqual(session.diskGrowNotice, grew, "A refresh started before expansion cannot clear the new result")
        XCTAssertNil(session.mutationReservation, "the reservation ends with the grow")

        var reply = "HVF 게스트 명령 응답 시간 초과"
        let runner: HvfDisplayDriverInstall.Runner = { _, _ in (reply, 0) }
        await session.extendGrownDisk(runner: runner)?.value
        XCTAssertEqual(session.diskGrowNotice, grew, "no report yet")
        reply = "BVDISK result=failed detail=busy"
        await session.extendGrownDisk(runner: runner)?.value
        XCTAssertEqual(session.diskGrowNotice, HvfDiskGrow.Outcome.failed(detail: "busy").retryNotice)
        reply = "BVDISK result=extended size=\(72 * gib)"
        await session.extendGrownDisk(runner: runner)?.value
        XCTAssertEqual(session.diskGrowNotice, HvfDiskGrow.Outcome.extended(bytes: 72 * gib).notice)
    }

    /// `BVAGENT SERVICE start` sends the extend through agent.ctl only for a VM the app grew.
    func testServiceStartSendsTheExtendOnlyAfterAGrow() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let session = try XCTUnwrap(fixture.library(probe: probe).hvfRuntimeDetailSession(for: saved))
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        func extendsSent() -> Int {
            ((try? String(contentsOf: control, encoding: .utf8)) ?? "")
                .split(separator: "\n").filter { $0 == HvfDiskGrow.extendCommand }.count
        }
        session.connectionState = .connected(host: "guest")
        session.handle(.serviceStart(tMs: 1))
        XCTAssertFalse(session.diskExtendInFlight)

        try Data("1\n".utf8).write(to: XCTUnwrap(HvfDiskGrow.grownFlag(config: session.config)))
        session.handle(.serviceStart(tMs: 2))
        session.handle(.serviceStart(tMs: 3))  // an agent restart while the first extend waits
        for _ in 0..<40 where extendsSent() == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(extendsSent(), 1)

        session.connectionState = .stopped  // the reply never comes: the wait ends with the guest
        for _ in 0..<40 where session.diskExtendInFlight { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(session.diskExtendInFlight)
        XCTAssertNil(session.diskGrowNotice)
    }

    /// The bundled helper grows the bundle's managed media and the flag follows; a VM holding the
    /// media (exit status 3) gets the stop-first message and no flag.
    func testAGrowRunsTheHelperOnTheBundleMediaAndSetsTheFlag() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("disk-grow-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo"), bundle = root.appendingPathComponent("vm/bundle")
        let disk = bundle.appendingPathComponent("disks/hvf-target.raw")
        let vars = bundle.appendingPathComponent("metadata/hvf-vars.fd")
        let helper = repo.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        for url in [disk, vars, helper] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data(count: 512).write(to: disk)
        try Data(count: 16).write(to: vars)
        let script = """
            #!/bin/sh
            echo "$@" >> "$0.args"
            [ -e "$0.in-use" ] && { echo 'grow: media is in use by a running VM' >&2; exit 3; }
            [ -e "$0.fails" ] && { echo 'grow: Permission denied (os error 13)' >&2; exit 1; }
            echo "disk_bytes $4"
            """
        XCTAssertTrue(FileManager.default.createFile(atPath: helper.path, contents: Data(script.utf8)))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        var config = HvfEngineConfig(
            targetDiskPath: disk.path, uefiVarsPath: vars.path,
            evidenceDir: bundle.appendingPathComponent("logs/hvf").path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4,
            clipboardSync: true, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: false,
            ctlFilePath: bundle.appendingPathComponent("metadata/hvf.ctl").path,
            vtpmStateDir: nil, vtpmKeyID: "test-vm")
        let plan = try XCTUnwrap(HvfDiskGrow.plan(config: config, repoRoot: repo))
        let marker = bundle.appendingPathComponent("metadata/disk-grown")
        XCTAssertEqual(plan.grownFlag, marker)

        XCTAssertEqual(try HvfDiskGrow.currentBytes(plan), 512)
        // A restored snapshot's disk is the one in use, whatever size the original has.
        let current = disk.deletingLastPathComponent().appendingPathComponent(LibraryDiskUsage.managedPairName + "/current")
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        try Data(count: 1024).write(to: current.appendingPathComponent("disk.raw"))
        XCTAssertEqual(try HvfDiskGrow.currentBytes(plan), 1024)
        XCTAssertEqual(try HvfDiskGrow.grow(plan, from: 1024, to: 72 * gib), 72 * gib)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "0\n", "no failed report yet")
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: helper.path + ".args"), encoding: .utf8),
                       "grow \(disk.path) \(vars.path) \(72 * gib) 1024\n")

        try FileManager.default.removeItem(at: marker)
        XCTAssertTrue(FileManager.default.createFile(atPath: helper.path + ".in-use", contents: nil))
        XCTAssertThrowsError(try HvfDiskGrow.grow(plan, from: 1024, to: 80 * gib)) { error in
            XCTAssertEqual(error.localizedDescription, HvfDiskGrow.stopFirst)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        // The helper's own text goes to the log; the user gets what to do.
        try FileManager.default.removeItem(atPath: helper.path + ".in-use")
        XCTAssertTrue(FileManager.default.createFile(atPath: helper.path + ".fails", contents: nil))
        XCTAssertThrowsError(try HvfDiskGrow.grow(plan, from: 1024, to: 80 * gib)) { error in
            XCTAssertEqual(error.localizedDescription, "Couldn’t expand the disk. Make sure the drive that holds "
                + "this VM is connected and has free space, then try again.")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        config.targetDiskPath = root.appendingPathComponent("elsewhere.raw").path
        XCTAssertNil(HvfDiskGrow.plan(config: config, repoRoot: repo), "only the bundle's managed media")
        XCTAssertNil(HvfDiskGrow.grownFlag(config: config))
    }
}
