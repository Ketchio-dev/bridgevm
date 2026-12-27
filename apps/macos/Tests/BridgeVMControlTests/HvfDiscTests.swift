import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfDiscTests: XCTestCase {
    func testMovedDiscExplainsFailedSuspendAndLiveSnapshotWithoutEjecting() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let fm = FileManager.default
        let input = URL(fileURLWithPath: session.config.evidenceDir).appendingPathComponent("input.ctl")
        let iso = fixture.root.appendingPathComponent("Install.iso")
        let helper = fixture.root.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        for file in [input, iso, helper, URL(fileURLWithPath: session.config.targetDiskPath),
                     URL(fileURLWithPath: session.config.uefiVarsPath)] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        XCTAssertNil(session.insertDisc(iso))
        session.discReported("BVDISC inserted: \(iso.path)")
        let failure = "No such file or directory (os error 2)"
        XCTAssertNil(session.discSaveFailure(failure), "A readable image doesn't explain a missing file")
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: iso.path)
        XCTAssertNotNil(session.discSaveFailure("Permission denied (os error 13)"))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: iso.path)
        try fm.moveItem(at: iso, to: fixture.root.appendingPathComponent("moved.iso"))
        XCTAssertEqual(session.requestSuspend(), .requested)
        session.suspendReported("BVSUSPEND failed: " + failure)
        XCTAssertTrue(session.pauseNotice?.contains("Eject Disc Image") == true, session.pauseNotice ?? "")
        let model = session.snapshotModel
        let work = model.create { try await session.runSnapshot($0, configuration: session.config) }
        for _ in 0..<100 where session.liveSaveReply == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(session.liveSaveReply)
        session.liveSaveReported("BVSAVE failed: " + failure)
        await work?.value
        XCTAssertTrue(model.status?.contains("Eject Disc Image") == true, model.status ?? "")
        XCTAssertEqual(session.disc, iso.path)
        XCTAssertFalse(try String(contentsOf: input, encoding: .utf8).contains("DISC eject"))
        session.suspendReported("BVSUSPEND failed: No space left on device (os error 28)")
        XCTAssertTrue(session.pauseNotice?.contains("full") == true)
        session.discReported("BVDISC ejected")
        session.suspendReported("BVSUSPEND failed: " + failure)
        XCTAssertEqual(session.pauseNotice, HvfSuspend.failedNotice(failure))
        let reopened = fixture.library(probe: HvfClipboardSyncProbe())
        let other = try XCTUnwrap(reopened.hvfRuntimeDetailSession(for: saved))
        other.discReported("BVDISC inserted: \(iso.path)")
        XCTAssertNil(other.discSaveFailure(failure), "A reattached app only knows the log path")
        XCTAssertNil(other.chosenDisc)
        var linux = session.config
        linux.linuxGuest = true
        let guest = HvfEngineSession(config: linux, repoRoot: fixture.root) { _ in false }
        guest.config.installerISO = iso.path
        XCTAssertNil(guest.discSaveFailure(failure), "The Linux installer ISO is separate from an inserted disc")
        guest.disc = iso.path
        guest.chosenDisc = iso.path
        XCTAssertTrue(guest.discSaveFailure(failure)?.contains("Eject Disc Image") == true)
    }

    func testLinuxDiscUsesTheLiveDriveWithoutChangingTheInstallerOrRunningPowerShell() throws {
        let f = try HvfRuntimeKeyboardDraftFixture(); defer { f.remove() }
        try f.withSession { session in
            session.config.linuxGuest = true
            session.config.installerISO = "/Installer.iso"
            session.beginOwnedInputBoot()
            session.connectionState = .booting
            let image = URL(fileURLWithPath: "/ISO/설치 도구.iso")
            XCTAssertNotNil(session.chooseDisc { _ in session.guestBootChanged(); return image })
            XCTAssertNil(try f.bytes(f.input))
            session.guestAsleep = true
            XCTAssertFalse(session.discAvailable)
            session.guestAsleep = false
            XCTAssertNil(session.chooseDisc { linux in XCTAssertTrue(linux); return image })
            session.handle(.unknown("BVDISC inserted: \(image.path)"))
            XCTAssertTrue(try XCTUnwrap(session.discNotice).contains("BVDISC"))
            XCTAssertTrue(HvfVirtualMachineMenuState(session: session).hasDisc)
            XCTAssertNil(session.mountDisc { _, _ in XCTFail("Windows only"); return ("", 1) })
            XCTAssertNil(session.ejectDisc())
            session.handle(.unknown("BVDISC ejected"))
            XCTAssertNil(session.disc)
            XCTAssertNil(session.discNotice)
            XCTAssertEqual(session.config.installerISO, "/Installer.iso")
            XCTAssertEqual(try f.bytes(f.input), Data("DISC insert \(image.path)\nDISC eject\n".utf8))
            XCTAssertEqual(try f.commands(), [])
        }
    }

    func testLateMountDoesNotHideAFailedReplacement() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.discReported("BVDISC inserted: /Discs/Setup.iso")
        session.serviceStarted = true
        await session.mountDisc { _, _ in
            session.discReported("BVDISC failed: /Discs/broken.iso: not a disc")
            return ("BVDISC mounted D", 0)
        }?.value
        XCTAssertEqual(session.disc, "/Discs/Setup.iso")
        XCTAssertEqual(session.discNotice, HvfDisc.insertFailed)

        session.serviceStarted = false
        session.discReported("BVDISC inserted: /Discs/Tools.iso")
        session.serviceStarted = true
        await session.mountDisc { _, _ in ("BVDISC mounted E", 0) }?.value
        XCTAssertEqual(session.discNotice, "“Tools.iso” is in Windows as drive E:")
    }

    func testMountNoticeBelongsToOneInsertionEvenWhenThePathIsReused() async throws {
        let f = try HvfRuntimeSessionStoreFixture()
        defer { f.clean() }
        let saved = f.config(); f.save(saved)
        let library = f.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let inserted = "BVDISC inserted: /Discs/Setup.iso"
        session.discReported(inserted)
        session.serviceStarted = true
        let work = session.mountDisc { _, _ in
            session.discReported("BVDISC ejected")
            session.serviceStarted = false
            session.discReported(inserted)
            return ("BVDISC mounted D", 0)
        }
        await work?.value
        XCTAssertNil(session.discNotice, "A late drive letter belongs to the ejected disc")
        session.serviceStarted = true
        await session.mountDisc { _, _ in ("BVDISC mounted F", 0) }?.value
        XCTAssertEqual(session.discNotice, "“Setup.iso” is in Windows as drive F:")
        let pending = session.mountDisc { _, _ in XCTFail("Old mount sent after restart"); return ("", -1) }
        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        session.discReported(inserted)
        await pending?.value
        XCTAssertNil(session.discNotice, "Windows needs to report its new drive letter")
    }

    func testADiscIsInsertedMountedPutBackAfterARestartAndEjected() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let iso = URL(fileURLWithPath: "/Discs/Office é 2024.iso")
        XCTAssertNotNil(session.insertDisc(iso), "nothing runs")

        let evidence = URL(fileURLWithPath: session.config.evidenceDir)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let input = evidence.appendingPathComponent("input.ctl")
        try Data().write(to: input)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        func sent() throws -> [String] {
            try String(contentsOf: input, encoding: .utf8).split(separator: "\n").map(String.init).filter { $0.hasPrefix("DISC") }
        }
        XCTAssertNotNil(session.insertDisc(URL(fileURLWithPath: "/a\nRESET")), "a path is one line")
        XCTAssertNil(session.insertDisc(iso))
        XCTAssertEqual(try sent(), ["DISC insert \(iso.path)"])
        XCTAssertNil(session.disc, "only the probe says it is in")

        session.serviceStarted = true
        session.discReported("BVDISC inserted: \(iso.path)")
        XCTAssertEqual(session.disc, iso.path)
        var commands: [String] = []
        await session.mountDisc { command, _ in commands.append(command); return ("| BVDISC mounted E\r\n", 0) }?.value
        XCTAssertEqual(commands, [HvfDisc.mountCommand])
        XCTAssertEqual(session.discNotice, "“Office é 2024.iso” is in Windows as drive E:")

        // A Windows restart starts a new VM process with an empty drive. The disc goes back in without Guest Tools.
        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        XCTAssertNil(session.disc)
        XCTAssertFalse(session.serviceStarted)
        XCTAssertFalse(session.vmmControlAvailable, "the new process would never read it")
        session.handle(.unknown("BVINPUT open"))
        XCTAssertEqual(try sent().count, 2)
        session.discReported("BVDISC inserted: \(iso.path)")
        // Another one that can't be read leaves this one in the drive, now and after a restart.
        XCTAssertNil(session.insertDisc(URL(fileURLWithPath: "/Discs/broken.iso")))
        session.discReported("BVDISC failed: /Discs/broken.iso: not a disc")
        session.disc = nil
        session.restoreDisc()
        XCTAssertEqual(try sent().last, "DISC insert \(iso.path)")
        session.discReported("BVDISC inserted: \(iso.path)")
        XCTAssertNil(session.ejectDisc())
        session.discReported("BVDISC ejected")
        XCTAssertNil(session.disc)
        session.discReported("BVDISC inserted: /Users/someone/secret") // not chosen here
        session.disc = nil
        session.restoreDisc()
        XCTAssertEqual(try sent().last, "DISC eject")
    }
}
