import Foundation
import AppKit
import GameController
import XCTest
@testable import BridgeVMControl

/// Pause and Resume as the app drives them: input.ctl `PAUSE`/`RESUME`, the probe's `BVPAUSE` lines.
@MainActor
final class HvfGuestPauseTests: XCTestCase {
    private typealias Owned = HvfOwnedRuntimeControllerTests.Fixture

    func testOnlyTheFocusedDisplaySendsGamepadChangesAndPauseReleasesTheButtons() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        session.connectionState = .connected(host: "WIN")
        session.beginOwnedInputBoot()
        let view = FBLayerView(session: session)
        defer { view.teardown() }
        view.show(NSImage(), guestSize: CGSize(width: 1280, height: 800))
        let controller = GCController.withExtendedGamepad()
        let pad = try XCTUnwrap(controller.extendedGamepad)
        pad.buttonA.setValue(1)
        pad.leftThumbstick.setValueForXAxis(-1, yAxis: 1)
        pad.dpad.setValueForXAxis(1, yAxis: -1)
        view.updateGamepad(focused: true, pad: pad)
        session.config.gamepadEnabled = true
        view.updateGamepad(focused: false, pad: pad)
        XCTAssertEqual(try input(f), "")
        let press = "GAMEPAD 1 3 0 0 0 16384 16384 0\n"
        let release = "GAMEPAD 0 8 16384 16384 0 16384 16384 0\n"
        view.updateGamepad(focused: true, pad: pad)
        view.updateGamepad(focused: true, pad: pad)
        XCTAssertEqual(try input(f), press)
        view.windowResignedKey()
        XCTAssertEqual(try input(f), press + release)
        view.updateGamepad(focused: true, pad: pad)
        view.updateGamepad(focused: true, pad: nil)
        XCTAssertEqual(try input(f), press + release + press + release)
        view.updateGamepad(focused: true, pad: pad)
        XCTAssertEqual(session.requestPause(), .requested)
        view.updateGamepad(focused: true, pad: pad)
        XCTAssertEqual(try input(f), String(repeating: press + release, count: 3) + "PAUSE\n")
    }

    func testOnlyAnUninterruptedHiddenIntervalPausesTheSameRun() async throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        session.connectionState = .connected(host: "WIN")
        session.beginOwnedInputBoot()
        let window = HvfCoveredPause(delay: .zero)
        window.update(session, covered: true, enabled: false)
        window.update(session, covered: true, enabled: true)
        window.update(session, covered: false, enabled: true)
        await Task.yield()
        XCTAssertEqual(try input(f), "")
        window.update(session, covered: true, enabled: true)
        await window.waiting?.value
        XCTAssertEqual(try input(f), "PAUSE\n")
        session.pauseReported("BVPAUSE paused")
        window.update(session, covered: true, enabled: false)
        XCTAssertEqual(try input(f), "PAUSE\nRESUME\n")
        session.pauseReported("BVPAUSE resumed")
        window.update(session, covered: true, enabled: true)
        session.guestBootChanged()
        await window.waiting?.value
        XCTAssertEqual(try input(f), "PAUSE\nRESUME\n")
    }

    func testRestoreOnlyResumesItsOwnMinimizePauseEvenBeforeTheReceipt() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        var window = HvfMinimizePause()
        window.minimize(session, enabled: false)
        session.config.virtioGpu2d = true
        session.config.secondDisplay = true
        window.minimize(session, enabled: true)
        XCTAssertEqual(try input(f), "")
        session.config.secondDisplay = false
        window.minimize(session, enabled: true)
        window.restore(session)
        session.pauseReported("BVPAUSE paused")
        session.pauseReported("BVPAUSE resumed")
        XCTAssertEqual(try input(f), "PAUSE\nRESUME\n")

        window.minimize(session, enabled: true)
        session.pauseReported("BVPAUSE paused")
        XCTAssertEqual(session.requestResume(), .requested) // from the library
        session.pauseReported("BVPAUSE resumed")
        XCTAssertEqual(session.requestPause(), .requested) // an explicit Pause overrides the window
        session.pauseReported("BVPAUSE paused")
        window.restore(session)
        window.minimize(session, enabled: true)
        window.restore(session)
        XCTAssertEqual(session.pause, .paused)
        XCTAssertEqual(try input(f), "PAUSE\nRESUME\nPAUSE\nRESUME\nPAUSE\n")
    }

    func testRestoreDoesNotResumeAFullDriveOrANewBoot() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        var window = HvfMinimizePause()
        window.minimize(session, enabled: true)
        session.storageReported("BVSTORAGE full errno=28 free=0")
        session.pauseReported("BVPAUSE paused")
        window.restore(session)
        XCTAssertEqual(session.pause, .paused)
        XCTAssertEqual(session.pauseNotice, HvfEngineSession.diskFullNotice)
        session.pauseReported("BVPAUSE resumed")
        window.minimize(session, enabled: true)
        session.guestBootChanged()
        session.pauseReported("BVPAUSE paused")
        window.restore(session)
        XCTAssertEqual(try input(f), "PAUSE\nPAUSE\n")
    }

    func testPauseDoesNotPollUnrelatedLogEventsOrNegotiateInput() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        try append("BVAGENT READY host=test t=1\nBVAGENT SERVICE start t=2\n", to: f)
        XCTAssertEqual(session.requestPause(), .requested)
        XCTAssertEqual(session.connectionState, .booting)
        XCTAssertFalse(session.serviceStarted)
        XCTAssertEqual(session.requestResume(), .requested)
        try append("BVPAUSE resumed paused_ms=0\n", to: f)
        session.poll()
        XCTAssertTrue(session.serviceStarted)
        XCTAssertEqual(session.requestPause(), .requested)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: f.base.config.ctlFilePath)), Data())
        XCTAssertEqual(try input(f), "PAUSE\nRESUME\nPAUSE\n")
    }

    /// The save finished, the runner exited, and the CLI said "Stopped" for a VM that was suspended.
    func testTheCLIRefusesAStopWhileTheVMIsBeingSuspended() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        let model = LibraryModel(rootURL: f.base.root, migrateLegacy: false,
            runtimeSessionFactory: { _ in session }, startsModelsAutomatically: false)
        let config = VMConfig(id: "work", name: "work", displayName: "Work", backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: f.base.root.appendingPathComponent("work").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "work", displayWidth: 1280, displayHeight: 720, installPending: false)
        XCTAssertTrue(model.hvfRuntimeSessions.session(for: config, libraryRoot: f.base.root) === session)
        let handlers = NativeRuntimeAppHandlers(appInstanceID: "app", validateOwner: {}, library: { model })
        f.controller.receive(.ready)
        session.pause = .suspending
        func stop(force: Bool) throws -> NativeRuntimeReply<NativeRuntimeStopObservation>? {
            try handlers.answer(.stop(vmID: config.slug, run: .init(f.controller.identity), force: force), expires: .infinity)
                as? NativeRuntimeReply<NativeRuntimeStopObservation>
        }
        XCTAssertEqual(try stop(force: false)?.reason, "Windows is being suspended. Start it again when that finishes.")
        XCTAssertNil(f.controller.operation)
        XCTAssertNotNil(try stop(force: true)?.observation)
    }

    func testTheCLISaysWhyARunningLinuxVMCannotBeSavedInASnapshot() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        session.config.linuxGuest = true
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        let model = LibraryModel(rootURL: f.base.root, migrateLegacy: false,
            runtimeSessionFactory: { _ in session }, startsModelsAutomatically: false)
        let config = VMConfig(id: "work", name: "work", displayName: "Work", backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: f.base.root.appendingPathComponent("work").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "work", displayWidth: 1280, displayHeight: 720, installPending: false)
        XCTAssertTrue(model.hvfRuntimeSessions.session(for: config, libraryRoot: f.base.root) === session)
        let handlers = NativeRuntimeAppHandlers(appInstanceID: "app", validateOwner: {}, library: { model })
        f.controller.receive(.ready)
        func refusal() throws -> String? {
            let reply = try handlers.answer(.liveSnapshot(vmID: config.slug, run: .init(f.controller.identity), name: nil),
                                            expires: .infinity)
            return (reply as? NativeRuntimeReply<NativeLiveSnapshot>)?.reason
        }
        XCTAssertEqual(try refusal(),
            "The VM isn’t ready for a snapshot. Wait until it is running and other operations finish, then try again.")
        session.config.dataDisks = ["data-1.raw"]
        XCTAssertEqual(try refusal(), "Snapshots don’t include data disks, so shut down Linux before creating one.")
    }

    func testTheMicrophoneNoticeWarnsWhenItsShutdownDiscardsChanges() throws {
        struct Allowed: HvfMicrophonePermission {
            let status = HvfMicrophoneStatus.authorized
            func requestAccess(_ completion: @escaping @MainActor (Bool) -> Void) { XCTFail("already allowed") }
        }
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        session.config.microphoneEnabled = true
        XCTAssertEqual(session.microphoneNotice(Allowed()), HvfMicrophoneNotice.restart)
        session.config.rollback = true
        XCTAssertEqual(session.microphoneNotice(Allowed()), HvfMicrophoneNotice.restart + " " + HvfRollback.shutdownWarning)
    }

    func testTheCLIRefusesPauseAfterTheHelperExitsButBeforeItsRunnerDoes() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        let model = LibraryModel(rootURL: f.base.root, migrateLegacy: false,
            runtimeSessionFactory: { _ in session }, startsModelsAutomatically: false)
        let config = VMConfig(id: "work", name: "work", displayName: "Work", backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: f.base.root.appendingPathComponent("work").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "",
            guestName: "work", displayWidth: 1280, displayHeight: 720, installPending: false)
        XCTAssertTrue(model.hvfRuntimeSessions.session(for: config, libraryRoot: f.base.root) === session)
        let handlers = NativeRuntimeAppHandlers(appInstanceID: "app", validateOwner: {}, library: { model })
        f.controller.receive(.ready)
        f.controller.receive(.helperStarted(pid: 1235, generation: 0))
        f.controller.receive(.helperReaped)
        XCTAssertTrue(f.process.isRunning)
        let reply = try handlers.answer(.pause(vmID: config.slug, run: .init(f.controller.identity), .pause), expires: .infinity)
        XCTAssertNotNil((reply as? NativeRuntimeReply<Bool>)?.reason)
        XCTAssertEqual(try input(f), "")
    }

    func testPauseWaitsForTheRestartedHelperToOpenInputButNotForGuestTools() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        f.controller.receive(.ready)
        f.controller.receive(.helperStarted(pid: 1235, generation: 0))
        try append("BVAGENT SERVICE start t=1\n", to: f)
        session.poll()
        XCTAssertTrue(session.serviceStarted)

        // The runner can report both events before the next log poll reads the reboot.
        try append(HvfGuestResetRecord.processRecreation + "\n", to: f)
        f.controller.receive(.helperReaped)
        XCTAssertFalse(session.pauseToggleAvailable)
        XCTAssertNotNil(session.requestPause().message)
        f.controller.receive(.helperStarted(pid: 1236, generation: 1))
        XCTAssertFalse(session.pauseToggleAvailable)
        session.poll()
        XCTAssertFalse(session.pauseToggleAvailable)
        XCTAssertEqual(try input(f), "", "the new helper starts at the end of input.ctl")

        try append("BVINPUT open\n", to: f)
        session.poll()
        XCTAssertFalse(session.serviceStarted)
        XCTAssertTrue(session.pauseToggleAvailable)
        XCTAssertEqual(session.togglePause(), .requested)
        XCTAssertEqual(try input(f), "PAUSE\n")
    }

    func testFirstPauseRefusesAReplacedChannelAndFailedPausePreservesKeyUp() throws {
        let f = try Owned(inputFile: true); defer { f.clean() }
        let session = bind(f)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        let channel = URL(fileURLWithPath: f.base.config.evidenceDir).appendingPathComponent("input.ctl")
        let original = channel.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: channel, to: original)
        try Data("other run\n".utf8).write(to: channel)
        XCTAssertNotNil(session.requestPause().message)
        XCTAssertEqual(try input(f), "other run\n")
        try FileManager.default.removeItem(at: channel)
        try FileManager.default.moveItem(at: original, to: channel)
        XCTAssertTrue(session.sendKeyDown("left", keyCode: 0x7b, repeat: false))
        try FileManager.default.moveItem(at: channel, to: original)
        XCTAssertNotNil(session.requestPause().message)
        try FileManager.default.moveItem(at: original, to: channel)
        session.sendKeyUp(keyCode: 0x7b)
        XCTAssertTrue(session.sendKeyDown("right", keyCode: 0x7c, repeat: false))
        XCTAssertEqual(session.requestPause(), .requested)
        XCTAssertEqual(try input(f), "KEY down:left\nKEY up:left\nKEY down:right\nKEY up:right\nPAUSE\n")
    }

    /// Keys and text do not reach a paused guest, from the press of Pause until the probe says the
    /// guest runs again.
    func testInputIsIgnoredFromPauseUntilTheGuestRunsAgain() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            XCTAssertTrue(session.sendKey("enter"))
            XCTAssertNotEqual(session.sendText("x"), .refused)
            XCTAssertEqual(session.requestPause(), .requested)
            XCTAssertFalse(session.sendKey("enter"), "ignored while the pause is under way")
            try fixture.appendLog("BVPAUSE vtimer offset: set=0x0 get=0x0 read=0x0 wanted=0x0\nBVPAUSE paused\n")
            session.poll()
            XCTAssertEqual(session.pause, .paused)
            XCTAssertFalse(session.sendKey("esc"), "ignored while paused")
            XCTAssertEqual(session.sendText("x"), .refused)
            XCTAssertEqual(session.requestResume(), .requested)
            try fixture.appendLog("BVPAUSE resumed paused_ms=60000 vtimer_offset=0x2b\n")
            session.poll()
            XCTAssertEqual(session.pause, .running)
            XCTAssertTrue(session.sendKey("enter"), "the guest takes input again")
            XCTAssertNotEqual(session.sendText("y"), .refused)
            XCTAssertEqual(try fixture.bytes(fixture.input), Data("PAUSE\nRESUME\n".utf8))
        }
    }

    /// Review on 3d9f317f: a Pause and a Resume the probe reads together never pause the VM. The probe
    /// answers the Resume for the running VM (`paused_ms=0`), and the app shows it running and takes
    /// input again. A Restart while the pause is under way resumes first and ends the same way.
    func testAPauseAndResumeReadTogetherEndRunning() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            XCTAssertEqual(session.requestPause(), .requested)
            XCTAssertEqual(session.requestResume(), .requested)
            try fixture.appendLog("BVPAUSE resumed paused_ms=0 vtimer_offset=0x0\n")
            session.poll()
            XCTAssertEqual(session.pause, .running)
            XCTAssertTrue(session.sendKey("enter"))

            XCTAssertEqual(session.requestPause(), .requested)
            XCTAssertEqual(session.requestRestart(), .requested(.windowsAsked))
            try fixture.appendLog("BVPAUSE resumed paused_ms=0 vtimer_offset=0x0\n")
            session.poll()
            XCTAssertEqual(session.pause, .running)
            XCTAssertEqual(try fixture.bytes(fixture.input), Data("PAUSE\nRESUME\nPAUSE\nRESUME\n".utf8))
        }
    }

    /// A Pause the probe refuses, or one nothing answers, leaves the VM running and says so; Pause
    /// works again afterwards.
    func testARefusedOrUnansweredPauseLeavesTheVMRunning() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            var now: TimeInterval = 100
            session.ownedStartNow = { now }
            session.beginOwnedInputBoot()
            session.connectionState = .booting
            XCTAssertEqual(session.requestPause(), .requested)
            try fixture.appendLog("BVPAUSE refused: a vCPU did not stop within 2s; the VM runs on\n")
            session.poll()
            XCTAssertEqual(session.pause, .running)
            XCTAssertNotNil(session.pauseNotice)

            XCTAssertEqual(session.requestPause(), .requested)
            XCTAssertNil(session.pauseNotice)
            now += HvfEngineSession.pauseAnswerTimeout
            session.poll()
            XCTAssertEqual(session.pause, .running, "no BVPAUSE answer: the VM still runs")
            XCTAssertNotNil(session.pauseNotice)
            XCTAssertEqual(session.requestPause(), .requested)
        }
    }

    /// A full Mac disk pauses Windows by itself, possibly in the middle of a drag. The Mac's mouse-up during
    /// that pause still goes to Windows on the route its press took, as a key-up does (sendKeyUp); it was
    /// dropped as paused input, so the button stayed down in Windows after Resume.
    func testAButtonReleasedDuringADiskFullPauseIsReleasedInWindows() throws {
        let size = CGSize(width: 100, height: 100), at = CGPoint(x: 10, y: 10)
        let full = "BVSTORAGE full errno=28 free=0 path=/System/Volumes/Data\nBVPAUSE paused\n"
        // The VMM's HID route: the probe reads input.ctl while paused and the guest sees the release at Resume.
        let legacy = try HvfRuntimeKeyboardDraftFixture()
        defer { legacy.remove() }
        try legacy.withSession { session in
            try legacy.connect(session)
            XCTAssertTrue(session.sendPointerPress(location: at, viewSize: size, imageSize: size).hasPrefix("legacy"))
            try legacy.appendLog(full)
            session.poll()
            XCTAssertEqual(session.pause, .paused)
            session.sendPointerRelease(location: at, viewSize: size, imageSize: size)
            let lines = String(decoding: try XCTUnwrap(try legacy.bytes(legacy.input)), as: UTF8.self)
                .split(separator: "\n").map(String.init)
            XCTAssertEqual(lines.count, 2, "\(lines)")
            XCTAssertTrue(lines.last?.hasPrefix("POINTER release:") == true, "\(lines)")
        }
        // The agent's ordered route: the release waits in the guest's queue until Windows runs again.
        let ordered = try HvfRuntimeKeyboardDraftFixture()
        defer { ordered.remove() }
        try ordered.withSession { session in
            try ordered.negotiateOrderedInput(session)
            XCTAssertEqual(session.sendPointerPress(location: at, viewSize: size, imageSize: size), "queued")
            let press = try XCTUnwrap(try ordered.commands().last).split(separator: " ")
            let label = press.prefix(2).joined(separator: " ")
            try ordered.appendLog("BVAGENT CMD \(label) exit=0\nBVINPUT_INSERTED \(press[1]) 1\nBVAGENT END \(label)\n" + full)
            session.poll()
            XCTAssertEqual(session.pause, .paused)
            let sent = try ordered.commands().count
            session.sendPointerRelease(location: at, viewSize: size, imageSize: size)
            session.poll() // the session keeps polling while the guest is parked
            XCTAssertEqual(try ordered.commands().count, sent + 1, "the release goes to the agent")
        }
    }

    /// A full Mac disk pauses the VM (`BVSTORAGE full …`, then `BVPAUSE paused`) and the app says so in
    /// one sentence. A Resume while the disk is still full is answered the same way and stays paused;
    /// once there is space it runs again. A full external drive is named, as it is the one to free up
    /// (the line's `path=` is the statfs mount point: `/System/Volumes/Data` for the Mac's startup disk).
    /// A plain Pause says nothing.
    func testAFullMacDiskPauseSaysSoAndAPlainPauseDoesNot() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.beginOwnedInputBoot()
            session.connectionState = .booting
            let full = "BVSTORAGE full errno=28 free=0 path=/System/Volumes/Data\nBVPAUSE paused\n"
            try fixture.appendLog(full)
            session.poll()
            XCTAssertEqual(session.pause, .paused)
            XCTAssertEqual(session.pauseNotice, HvfEngineSession.diskFullNotice)

            XCTAssertEqual(session.requestResume(), .requested)
            XCTAssertNil(session.pauseNotice)
            try fixture.appendLog(full)
            session.poll()
            XCTAssertEqual(session.pause, .paused, "still full: still paused")
            XCTAssertEqual(session.pauseNotice, HvfEngineSession.diskFullNotice)

            XCTAssertEqual(session.requestResume(), .requested)
            try fixture.appendLog("BVPAUSE resumed paused_ms=9000 vtimer_offset=0x2b\n")
            session.poll()
            XCTAssertEqual(session.pause, .running)
            XCTAssertNil(session.pauseNotice)

            try fixture.appendLog("BVSTORAGE full errno=28 free=4096 path=/Volumes/Mac SSD\nBVPAUSE paused\n")
            session.poll()
            XCTAssertEqual(session.pause, .paused)
            XCTAssertEqual(session.pauseNotice, "Windows is paused because “Mac SSD”, the drive with this VM, is full. Free up space on it, then choose Resume.")
            XCTAssertEqual(session.requestResume(), .requested)
            try fixture.appendLog("BVPAUSE resumed paused_ms=9000 vtimer_offset=0x2b\n")
            session.poll()
            XCTAssertEqual(session.pause, .running)

            XCTAssertEqual(session.requestPause(), .requested)
            try fixture.appendLog("BVPAUSE paused\n")
            session.poll()
            XCTAssertEqual(session.pause, .paused)
            XCTAssertNil(session.pauseNotice, "a plain pause says nothing")
        }
    }

    /// A guest reset (RESET while paused, or Windows restarting) ends the pause: the probe resumes first.
    func testAGuestResetEndsThePause() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        try fixture.withSession { session in
            session.beginOwnedInputBoot()
            session.connectionState = .booting
            XCTAssertEqual(session.requestPause(), .requested)
            try fixture.appendLog("BVPAUSE paused\n" + HvfGuestResetRecord.processRecreation + "\n")
            session.poll()
            XCTAssertEqual(session.pause, .running)
        }
    }

    /// A paused Windows cannot shut down: Stop (and quit, which stops the same way) resumes it before
    /// asking Windows to shut down (the power button press).
    func testStopWhilePausedResumesTheGuestFirst() throws {
        let f = try Owned(); defer { f.clean() }
        let session = bind(f)
        f.controller.receive(.ready)
        session.beginOwnedInputBoot()
        session.connectionState = .booting
        XCTAssertEqual(session.requestPause(), .requested)
        try append("BVPAUSE paused\n", to: f)
        session.poll()
        XCTAssertEqual(session.pause, .paused)

        XCTAssertEqual(session.stopOwned(expectedToken: f.controller.identity.token), .requested)
        // RESUME before the Stop's power button press: Windows has to run to shut down.
        XCTAssertEqual(try input(f), "PAUSE\nRESUME\nPOWERBUTTON\n")
        XCTAssertEqual(session.pause, .resuming(sentAt: f.clock.value))
    }

    /// An app that attaches to a helper the previous app left paused resumes it; one that is not
    /// paused gets nothing.
    /// An app that reattaches to a VM paused for a full disk and resumed since shows no disk-full notice.
    func testReattachAfterADiskFullPauseWasResumedShowsNoNotice() throws {
        let f = try Owned(); defer { f.clean() }
        try FileManager.default.createDirectory(atPath: f.base.config.evidenceDir, withIntermediateDirectories: true)
        try append("BVSTORAGE full errno=28 free=0 path=/System/Volumes/Data\nBVPAUSE paused\n"
                   + "BVPAUSE resumed paused_ms=9000 vtimer_offset=0x2b host_slept_ticks=0\n", to: f)
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root,
            processIsRunning: { _ in true }, vtpmKeyProvider: f.base.keys)
        XCTAssertTrue(session.attachToRunningVM(reportRefusal: false))
        XCTAssertEqual(session.pause, .running)
        XCTAssertNil(session.pauseNotice, "the VM runs; the old disk-full notice is stale")
        session.markStopped()
    }

    /// A run.log longer than one poll's read (over 1 MiB after a long run): the paused VM still runs again once
    /// the backlog is read, and only once.
    func testReattachingResumesAPausedVMWhoseRunLogIsLongerThanOneRead() throws {
        let f = try Owned(); defer { f.clean() }
        try FileManager.default.createDirectory(atPath: f.base.config.evidenceDir, withIntermediateDirectories: true)
        let filler = String(repeating: "live input accepted: command=Key(\"a\")\n", count: 30_000)
        try append(filler + "BVPAUSE paused\n", to: f)
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root,
            processIsRunning: { _ in true }, vtpmKeyProvider: f.base.keys)
        XCTAssertTrue(session.attachToRunningVM(reportRefusal: false))
        session.poll()
        session.poll()
        XCTAssertEqual(try? input(f), "RESUME\n")
        guard case .resuming = session.pause else { return XCTFail("\(session.pause)") }
        session.markStopped()
    }

    func testReattachingResumesAPausedVM() throws {
        let f = try Owned(); defer { f.clean() }
        try FileManager.default.createDirectory(atPath: f.base.config.evidenceDir, withIntermediateDirectories: true)
        let running = HvfEngineSession(config: f.base.config, repoRoot: f.base.root,
            processIsRunning: { _ in true }, vtpmKeyProvider: f.base.keys)
        try append("BVPAUSE paused\nBVPAUSE resumed paused_ms=5000 vtimer_offset=0x7270e00\n", to: f)
        XCTAssertTrue(running.attachToRunningVM(reportRefusal: false))
        XCTAssertEqual(running.pause, .running)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.base.config.evidenceDir + "/input.ctl"))
        running.markStopped()

        let paused = HvfEngineSession(config: f.base.config, repoRoot: f.base.root,
            processIsRunning: { _ in true }, vtpmKeyProvider: f.base.keys)
        try append("BVPAUSE paused\n", to: f)
        XCTAssertTrue(paused.attachToRunningVM(reportRefusal: false))
        XCTAssertEqual(try input(f), "RESUME\n")
        guard case .resuming = paused.pause else { return XCTFail("\(paused.pause)") }
        paused.markStopped()
    }

    private func bind(_ f: Owned) -> HvfEngineSession {
        let session = HvfEngineSession(config: f.base.config, repoRoot: f.base.root,
            processIsRunning: { _ in false }, vtpmKeyProvider: f.base.keys)
        session.process = f.process
        session.ownedProcessIdentity = f.controller.identity
        session.ownedController = f.controller
        session.ownedStartNow = { f.clock.value }
        let token = f.controller.identity.token
        f.controller.onChange = { [weak session] in session?.ownedRuntimeChanged(token: token) }
        try? FileManager.default.createDirectory(atPath: f.base.config.evidenceDir, withIntermediateDirectories: true)
        return session
    }

    private func input(_ f: Owned) throws -> String {
        try String(contentsOfFile: f.base.config.evidenceDir + "/input.ctl", encoding: .utf8)
    }

    private func append(_ text: String, to f: Owned) throws {
        let log = URL(fileURLWithPath: f.base.config.evidenceDir).appendingPathComponent("run.log")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }
}
