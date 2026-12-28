import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfPortForwardsTests: XCTestCase {
    private func forwardArguments(_ config: HvfEngineConfig) -> [String] {
        let args = config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p")
        return args.indices.filter { args[$0] == "--net-forward" }.map { args[$0 + 1] }
    }

    /// A VM forwards nothing until the user saves forwards; saved ones reach every launch of it.
    /// Forwards changed while Windows ran whose save at the stop failed are replaced by a later change made while
    /// stopped: the old forwards can't come back at the next stop, and the "not saved" message goes.
    func testForwardsSavedWhileStoppedReplaceALiveChangeWhoseSaveAtStopFailed() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertTrue(session.applyPortForwards("8080:80") == ("8080:80", nil))
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        try FileManager.default.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
        session.connectionState = .connected(host: "guest")
        session.handle(.serviceStart(tMs: 1))
        XCTAssertTrue(session.applyPortForwards("8080:80, 3390:3389") == ("8080:80, 3390:3389", nil))
        session.connectionState = .stopped
        XCTAssertNotNil(HvfHostSettingLiveSave.saveIfStopped(session,
            publish: { _, _ in .notPublished(CocoaError(.fileWriteOutOfSpace)) }))
        XCTAssertEqual(library.latestConfiguration(for: saved).portForwards, "8080:80")

        XCTAssertTrue(session.applyPortForwards("9090:90") == ("9090:90", nil))
        XCTAssertNil(HvfHostSettingLiveSave.pending[saved.slug], "the newer choice replaces it")
        XCTAssertNil(session.hostSettingsSaveMessage)
        session.markStopped()
        XCTAssertEqual(library.latestConfiguration(for: saved).portForwards, "9090:90")
    }

    func testClearingAnUnsavedLiveForwardStaysClearedWhenSettingsReopens() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "guest")
        session.handle(.serviceStart(tMs: 1))
        XCTAssertNil(session.applyPortForwards("8080:80").message)
        session.connectionState = .stopped
        XCTAssertNotNil(HvfHostSettingLiveSave.saveIfStopped(session,
            publish: { _, _ in .notPublished(CocoaError(.fileWriteOutOfSpace)) }))

        let draft = HvfVMSettingsDraft(session: session)
        XCTAssertEqual(draft.forwards, "8080:80")
        draft.forwards = ""
        XCTAssertTrue(draft.commitForwards())
        XCTAssertNil(HvfHostSettingLiveSave.pending[saved.slug])
        XCTAssertNil(library.latestConfiguration(for: saved).portForwards)
        XCTAssertEqual(HvfVMSettingsDraft(session: session).forwards, "")
        XCTAssertEqual(forwardArguments(session.config), [])
    }

    func testLinuxPortForwardEditorNamesLinuxWhenRejectingAnEdit() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config("fedora")
        saved.bootMode = HvfLinuxGuest.bootMode
        saved.portForwards = "2222:22"
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let draft = HvfVMSettingsDraft(session: session)

        for edit in ["2222:22, 2222", "2222:22, 2222:80"] {
            draft.forwards = edit
            XCTAssertFalse(draft.commitForwards())
            XCTAssertTrue(try XCTUnwrap(draft.forwardsMessage).contains("Linux port"))
            XCTAssertEqual(draft.forwards, edit)
        }
        XCTAssertEqual(library.latestConfiguration(for: saved).portForwards, "2222:22")
    }

    func testCableChangeRequiresCurrentRunningBootAndWaitsForTheHelper() throws {
        let f = try HvfRuntimeKeyboardDraftFixture(); defer { f.remove() }
        try f.withSession { session in
            var now: TimeInterval = 1
            session.ownedStartNow = { now }
            session.beginOwnedInputBoot()
            session.connectionState = .connected(host: "fixture")
            let boot = session.guestBoot
            let notice = session.portForwardNotice
            @MainActor func set(_ up: Bool) { session.setNetworkConnected(up, boot: boot) }
            set(false) // No adapter.
            session.config.virtioNet = true
            session.config.portForwards = [.init(host: 8080, guest: 80)]
            session.pauseReported("BVPAUSE paused")
            set(false)
            session.pauseReported("BVPAUSE resumed")
            session.guestAsleep = true
            set(false)
            session.guestAsleep = false
            XCTAssertNil(try f.bytes(f.input))
            set(false)
            set(false)
            XCTAssertFalse(notice.disconnected)
            XCTAssertFalse(session.canChangeNetworkCable)
            XCTAssertEqual(try f.bytes(f.input), Data("NETLINK down\n".utf8))
            try f.appendLog("BVNET dns-unreachable\nBVNET cable=down\n")
            session.poll()
            XCTAssertTrue(notice.disconnected)
            XCTAssertTrue(try XCTUnwrap(notice.text).contains("disconnected"))
            XCTAssertFalse(notice.dnsUnreachable)
            set(false) // A stale Disconnect must not reconnect it.
            set(true)
            now += 6
            session.poll()
            XCTAssertTrue(notice.disconnected)
            XCTAssertNotNil(notice.cableFailure)
            session.handle(.unknown("BVNET forward-off host=8080 guest=80"))
            session.handle(.unknown("BVNET cable=up"))
            XCTAssertFalse(notice.disconnected)
            XCTAssertNil(notice.cableFailure)
            XCTAssertEqual(notice.off, session.config.portForwards)
            XCTAssertTrue(session.config.virtioNet)
            session.handle(.unknown("BVNET cable=down"))
            session.handle(.unknown(HvfGuestResetRecord.processRecreation))
            XCTAssertFalse(notice.disconnected)
            session.handle(.unknown("BVINPUT open"))
            set(false) // Action captured before reboot.
            XCTAssertEqual(try f.bytes(f.input), Data("NETLINK down\nNETLINK up\n".utf8))
            XCTAssertEqual(try f.commands(), [])
        }
    }

    func testSavedPortForwardsReachTheRunner() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertEqual(forwardArguments(session.config), [])

        XCTAssertTrue(session.applyPortForwards(" 8080:80,3390 : 3389 ") == ("8080:80, 3390:3389", nil))
        let latest = library.latestConfiguration(for: saved)
        XCTAssertEqual(latest.portForwards, "8080:80, 3390:3389")
        var launch = try XCTUnwrap(HvfEngineConfig.libraryVM(latest, rootURL: library.rootURL,
            e2eHostDiagnosticStopAdmitted: library.e2eHostDiagnosticStopAdmitted))
        XCTAssertEqual(forwardArguments(launch), ["8080:80", "3390:3389"])
        launch.virtioNet = false
        XCTAssertEqual(forwardArguments(launch), [], "no network, no forwards")

        // A typo is refused in one sentence and the saved forwards stay.
        let refused = session.applyPortForwards("8080:80, 3390")
        XCTAssertEqual(refused.text, "8080:80, 3390")
        XCTAssertNotNil(refused.message)
        XCTAssertEqual(library.latestConfiguration(for: saved).portForwards, "8080:80, 3390:3389")

        // Clearing the field restores the never-touched registration.
        XCTAssertTrue(session.applyPortForwards("") == ("", nil))
        XCTAssertNil(library.latestConfiguration(for: saved).portForwards)
    }

    /// Forwards could change only with Windows shut down. With Guest Tools connected they now change at once
    /// (the VMM opens and closes its Mac ports), and vm.json follows at the stop.
    func testForwardsChangeWhileWindowsRunsAndAreSavedAtTheStop() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertTrue(session.applyPortForwards("8080:80") == ("8080:80", nil))
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        try FileManager.default.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
        session.connectionState = .connected(host: "guest")
        session.handle(.serviceStart(tMs: 1))
        XCTAssertTrue(session.portForwardsLive)
        session.handle(.unknown("BVNET forward-off host=8080 guest=80"))
        XCTAssertNotNil(session.portForwardNotice.text)

        XCTAssertTrue(session.applyPortForwards("8080:80,3390:3389") == ("8080:80, 3390:3389", nil))
        let sent = ((try? String(contentsOf: control, encoding: .utf8)) ?? "").split(separator: "\n")
            .filter { $0.hasPrefix("BVNETFORWARD") }
        XCTAssertEqual(sent, ["BVNETFORWARD 8080:80, 3390:3389"])
        XCTAssertNil(session.portForwardNotice.text, "the VMM says again which ones it couldn’t open")
        XCTAssertEqual(HvfPortForwards.text(session.config.portForwards), "8080:80, 3390:3389", "what Settings shows")
        XCTAssertEqual(library.latestConfiguration(for: saved).portForwards, "8080:80", "vm.json waits for the stop")
        // Windows restarts: a new VM process opens the forwards of the start, so the change goes again.
        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        session.handle(.serviceStart(tMs: 2))
        let again = ((try? String(contentsOf: control, encoding: .utf8)) ?? "").split(separator: "\n")
            .filter { $0.hasPrefix("BVNETFORWARD") }
        XCTAssertEqual(again, ["BVNETFORWARD 8080:80, 3390:3389", "BVNETFORWARD 8080:80, 3390:3389"])
        session.connectionState = .stopped
        session.markStopped()
        XCTAssertEqual(library.latestConfiguration(for: saved).portForwards, "8080:80, 3390:3389")
        XCTAssertTrue(session.liveControlLines.isEmpty, "the next start opens what vm.json holds")
        XCTAssertNil(library.operationError)
    }

    /// Linux has no BridgeVM agent, and its forwards could change only while it was shut down. The Mac side does the
    /// work, so they change at once, and a restart of Linux keeps them.
    func testLinuxForwardsChangeWithoutAnAgentAndAreSavedAtTheStop() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config("fedora")
        saved.bootMode = HvfLinuxGuest.bootMode
        saved.portForwards = "8080:80"
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        try FileManager.default.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertFalse(session.portForwardsLive)
        session.connectionState = .booting
        XCTAssertTrue(session.portForwardsLive)
        XCTAssertFalse(HvfPortForwardSetting(session: session, text: .constant("")).isDisabled)

        XCTAssertTrue(session.applyPortForwards("2222:22") == ("2222:22", nil)) // 8080 removed live
        XCTAssertEqual(try String(contentsOf: control, encoding: .utf8), "BVNETFORWARD 2222:22\n")
        XCTAssertEqual(library.latestConfiguration(for: saved).portForwards, "8080:80", "vm.json waits for the stop")

        // The new helper opens the start's forwards first, then reads the current ones from the control file.
        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        session.handle(.unknown("BVNET forward-off host=8080 guest=80"))
        session.handle(.unknown("BridgeVM device shape:"))
        XCTAssertNil(session.portForwardNotice.text, "no rule for Mac port 8080 is left")
        session.handle(.unknown("BVNET forward-off host=2222 guest=22"))
        XCTAssertNotNil(session.portForwardNotice.text)
        session.handle(.unknown("BVNET forward-on host=2222 guest=22"))
        XCTAssertNil(session.portForwardNotice.text, "the port became free and opened")

        // A control file that can't be written: the message names Linux, and the rules stay.
        try FileManager.default.removeItem(at: control)
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: false)
        let refused = session.applyPortForwards("2222:22, 3000:3000")
        XCTAssertEqual(refused.message, "BridgeVM couldn’t change the port forwards while Linux runs. Shut down Linux, then try again.")
        XCTAssertEqual(HvfPortForwards.text(session.config.portForwards), "2222:22")

        session.connectionState = .stopped
        session.markStopped()
        XCTAssertEqual(library.latestConfiguration(for: saved).portForwards, "2222:22")
    }

    /// A Mac port another app holds (or a second rule for the same Mac port) was only a run.log line:
    /// the VM ran without that forward and nothing said so.
    func testAForwardTheMacCannotOpenIsNamedAndARepeatedMacPortIsRefused() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertTrue(session.applyPortForwards("8080:80, 8080:8080") == ("8080:80, 8080:8080", HvfPortForwards.repeatedMessage))
        XCTAssertNil(library.latestConfiguration(for: saved).portForwards)
        // 80:80 was saved, then the VMM couldn't open Mac port 80 and the notice blamed another app.
        XCTAssertTrue(session.applyPortForwards("8080:80, 443:443") == ("8080:80, 443:443", HvfPortForwards.reservedMessage))
        XCTAssertNil(library.latestConfiguration(for: saved).portForwards)
        session.handle(.unknown("BVNET forward-off host=80 guest=80"))
        XCTAssertEqual(session.portForwardNotice.text,
            "Mac port 80 doesn’t reach Windows port 80 because macOS keeps ports below 1024 for itself. Choose a Mac port from 1024 up in Settings.")
        session.resetObservedRuntimeState(clearEvents: false)

        // The line net_nat/port_forward.rs forward_off_line writes (its test checks the same text).
        for line in ["BVNET forward-off host=8080 guest=80", "BVNET forward-off host=8080 guest=80\r"] {
            session.handle(.unknown(line))
        }
        XCTAssertEqual(session.portForwardNotice.text,
            "Another app or another BridgeVM VM is using Mac port 8080, so it doesn’t reach Windows port 80. Quit that app or shut down that VM, and BridgeVM opens the port within a few seconds. Or choose another Mac port in Settings.")
        session.handle(.unknown("BVNET forward-off host=3390 guest=3389"))
        session.handle(.unknown("BVNET forward-off host=x guest=1"))
        XCTAssertEqual(session.portForwardNotice.text,
            "Other apps or other BridgeVM VMs are using Mac ports 8080, 3390, so they don’t reach Windows. Quit those apps or shut down those VMs, and BridgeVM opens the ports within a few seconds. Or choose other Mac ports in Settings.")
        // The VMM opened one on a later try (forward_on_line; its test checks the same text), then the other.
        session.handle(.unknown("BVNET forward-on host=8080 guest=80\r"))
        XCTAssertEqual(session.portForwardNotice.off, [HvfPortForward(host: 3390, guest: 3389)])
        session.handle(.unknown("BVNET forward-on host=3390 guest=3389"))
        XCTAssertNil(session.portForwardNotice.text, "both ports are open")
        session.handle(.unknown("BVNET forward-off host=8080 guest=80"))
        session.resetObservedRuntimeState(clearEvents: false)
        XCTAssertNil(session.portForwardNotice.text, "a new run opens the ports again")

        // A forward whose Windows port refuses or never answers (net_nat/port_forward.rs): the Mac
        // client only saw its connection close.
        session.handle(.unknown("BVNET forward-unanswered guest=3389"))
        XCTAssertEqual(session.portForwardNotice.text,
            "Windows isn’t accepting forwarded connections on port 3389. Start the app that should listen there, or allow it in Windows Defender Firewall.")
        session.handle(.unknown("BVNET forward-answered guest=3389"))
        XCTAssertNil(session.portForwardNotice.text, "a connection that opens clears it")
    }

    /// A rule removed while Windows ran comes back in a helper recreated by a Windows restart (it starts with the
    /// start's settings) until Guest Tools resends the current rules. Its failure there named a Mac port that
    /// Settings no longer had, until the VM was shut down.
    func testARuleRemovedWhileWindowsRanIsNotBlamedAfterARestart() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertTrue(session.applyPortForwards("8080:80") == ("8080:80", nil))
        let control = URL(fileURLWithPath: session.config.ctlFilePath)
        try FileManager.default.createDirectory(at: control.deletingLastPathComponent(), withIntermediateDirectories: true)
        session.connectionState = .connected(host: "guest")
        session.handle(.serviceStart(tMs: 1))
        XCTAssertTrue(session.applyPortForwards("3390:3389") == ("3390:3389", nil)) // 8080 removed live
        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        session.handle(.unknown("BVNET forward-off host=8080 guest=80")) // the start's 8080, now another VM's
        session.handle(.serviceStart(tMs: 2)) // BVNETFORWARD 3390:3389 goes again
        XCTAssertEqual(HvfPortForwards.text(session.config.portForwards), "3390:3389")
        XCTAssertNil(session.portForwardNotice.text, "no rule for Mac port 8080 is left")
        session.connectionState = .stopped; session.markStopped()
    }

    /// A Windows restart recreates the helper (exit 42),
    /// whose new NAT opens every forward again and says forward-off only for a port it still can't open; the
    /// notice stayed until the VM was shut down. A reboot inside the same helper keeps its NAT, and the notice.
    func testAForwardNoticeGoesWhenWindowsRestartsInANewHelper() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.handle(.unknown("BVNET forward-off host=8080 guest=80"))
        session.handle(.unknown(HvfGuestResetRecord.inProcessRebootPrefix + "1/8"))
        XCTAssertNotNil(session.portForwardNotice.text, "the same NAT still has the port off")

        session.handle(.unknown(HvfGuestResetRecord.processRecreation))
        session.handle(.serviceStart(tMs: 2))
        XCTAssertNil(session.portForwardNotice.text, "the new helper opened Mac port 8080")
        session.handle(.unknown("BVNET forward-off host=8080 guest=80"))
        XCTAssertNotNil(session.portForwardNotice.text, "still held: it says so again")
    }

    /// The lines net_nat/host_socket.rs prints when sends to the Mac's DNS server on its own network
    /// fail as they do with Local Network access off, and when a reply comes back. Windows resolved
    /// no names and nothing said why.
    func testUnreachableDNSIsShownUntilAReplyComesBack() {
        let notice = HvfPortForwardNotice()
        notice.consume("BVNET dns-unreachable\r")
        XCTAssertEqual(notice.text, HvfPortForwardNotice.dnsUnreachableText)
        XCTAssertTrue(notice.text?.contains("Privacy & Security > Local Network") == true)
        notice.consume("BVNET forward-off host=8080 guest=80")
        XCTAssertEqual(notice.text?.hasPrefix(HvfPortForwardNotice.dnsUnreachableText + " Another app or another BridgeVM VM is using Mac port 8080"), true)
        notice.consume("BVNET dns-reachable")
        XCTAssertEqual(notice.text?.hasPrefix("Another app or another BridgeVM VM is using Mac port 8080"), true)
        notice.consume("BVNET dns-unreachable")
        notice.reset()
        XCTAssertNil(notice.text)
    }

    func testAHandEditedEntryThatDoesNotParseIsLeftOut() {
        XCTAssertEqual(HvfPortForwards.saved("8080:80, junk, 0:22, 2222:22"),
                       [HvfPortForward(host: 8080, guest: 80), HvfPortForward(host: 2222, guest: 22)])
        XCTAssertNil(HvfPortForwards.parse("70000:80"))
    }

    func testACloneForwardsNothing() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var template = fixture.config()
        template.portForwards = "8080:80"
        let bundle = fixture.root.appendingPathComponent("copy/bundle.vmbridge", isDirectory: true)
        XCTAssertNil(template.windowsCloneRegistration(slug: "copy", name: "Copy", bundle: bundle).portForwards)
        template.startWithBridgeVM = true
        XCTAssertNil(template.windowsCloneRegistration(slug: "copy", name: "Copy", bundle: bundle).startWithBridgeVM,
                     "a copy does not also start when BridgeVM opens")
    }
}
