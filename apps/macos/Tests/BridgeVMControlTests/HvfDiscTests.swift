import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfDiscTests: XCTestCase {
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
