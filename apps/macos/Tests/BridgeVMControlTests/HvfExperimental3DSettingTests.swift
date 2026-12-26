import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfExperimental3DSettingTests: XCTestCase {
    private let publish: HvfEngineSession.RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }

    /// vm.json's `experimental3DAllowed` went through neither keepingRuntimePreferences nor
    /// adoptingSavedPreferences, so saving it replaced the stopped session (Settings showed the
    /// reload notice) and the session kept starting with the old display.
    func testSavingThe3DChoiceRebindsTheStoppedSessionForItsNextStart() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        var saved = fixture.config(); saved.virtioDisplayDriverInstalled = true; fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        XCTAssertFalse(session.config.virtioGpu3d)
        XCTAssertTrue(session.config.virtioGpu2d)

        for on in [true, false] {
            XCTAssertNil(session.saveLibraryPreference("3D graphics", publish: publish) { $0.experimental3DAllowed = on })
            let latest = library.latestConfiguration(for: saved)
            XCTAssertEqual(latest.experimental3DAllowed, on)
            XCTAssertTrue(library.hvfRuntimeDetailSession(for: latest) === session, "rebound in place, \(on)")
            XCTAssertFalse(library.showsSettingsReloadNotice, "\(on)")
            XCTAssertEqual(session.config.libraryContext?.config, latest)
            XCTAssertEqual(session.config.virtioGpu3d, on)
            XCTAssertEqual(session.config.virtioGpu2d, !on, "the 2D device only with 3D off")
        }
    }

    /// The Settings toggle saves the choice only while Windows is shut down; it applies at the next start.
    func testTheToggleSavesTheChoiceWhileStoppedAndRefusesWhileRunning() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))

        XCTAssertTrue(session.applyExperimental3DToggle(true, publish: publish) == (true, nil))
        XCTAssertEqual(library.latestConfiguration(for: saved).experimental3DAllowed, true)
        XCTAssertTrue(session.config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f",
                                                     probePath: "p").contains("--virtio-gpu-3d"))

        session.connectionState = .booting
        let refused = session.applyExperimental3DToggle(false, publish: publish)
        XCTAssertTrue(refused.isOn, "a running VM keeps the display it started with")
        XCTAssertNotNil(refused.message)
        session.connectionState = .stopped

        XCTAssertTrue(session.applyExperimental3DToggle(false, publish: publish) == (false, nil))
        XCTAssertEqual(library.latestConfiguration(for: saved).experimental3DAllowed, false)
        // Windows keeps the newer-dated 3D driver on the 2D device (live check): the switch alone is not the way back.
        XCTAssertTrue(HvfGraphics3DSetting.explanation.contains("choose Remove 3D Driver to go back to the standard display driver"))
        XCTAssertTrue(HvfGraphics3DSetting.explanation.contains("turning this off alone leaves Windows with a basic display"))
    }

    /// Installing the 3D driver turns 3D on from the next start, removing it turns 3D off; the change
    /// waits for the stop like the display driver flag.
    func testThe3DDriverActionsSaveTheChoiceWhenWindowsStops() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config(); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        for use3D in [true, false] {
            session.connectionState = .connected(host: "guest")
            XCTAssertNil(HvfDisplayDriverFlag.record3D(use3D, session, publish: publish))
            XCTAssertEqual(HvfDisplayDriverFlag.pending[saved.slug], .init(use3D: use3D))
            XCTAssertFalse(session.displayDriverRestartRequired, "the 2D driver's Restart Now stays the 2D driver's")
            session.markStopped()
            let latest = library.latestConfiguration(for: saved)
            XCTAssertEqual(latest.experimental3DAllowed, use3D)
            XCTAssertEqual(session.config.virtioGpu3d, use3D)
            XCTAssertNil(HvfDisplayDriverFlag.pending[saved.slug])
        }
    }

    /// A 3D driver change that could not be confirmed at the stop is retried later; the user's own choice
    /// in Settings since then wins, and the 2D driver flag waiting beside it is still saved.
    func testTheSettingsChoiceReplacesAPending3DDriverChange() throws {
        let unsynced: HvfEngineSession.RegistrationPublish = { _ = VMRegistrationWriter.commit($0, to: $1)
            return .publishedButUnsynced(CocoaError(.fileWriteUnknown)) }
        let refused: HvfEngineSession.RegistrationPublish = { _, _ in .notPublished(CocoaError(.fileWriteOutOfSpace)) }
        for use3D in [true, false] {
            for driver in [false, true] {
                for stopSave in [unsynced, refused] {
                    for choiceSave in [publish, unsynced] {
                        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
                        defer { fixture.clean() }
                        var saved = fixture.config(); saved.experimental3DAllowed = !use3D; fixture.save(saved)
                        let library = fixture.library(probe: probe)
                        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
                        session.connectionState = .connected(host: "guest")
                        if driver { HvfDisplayDriverFlag.record(session) }
                        HvfDisplayDriverFlag.record3D(use3D, session)
                        let waiting = HvfDisplayDriverFlag.Pending(displayDriver: driver, use3D: use3D)
                        XCTAssertNotNil(session.applyExperimental3DToggle(!use3D, publish: publish).message, "running")
                        XCTAssertEqual(HvfDisplayDriverFlag.pending[saved.slug], waiting)
                        session.connectionState = .stopped
                        XCTAssertNotNil(HvfDisplayDriverFlag.saveIfStopped(session, publish: stopSave))
                        if !session.config.virtioGpu3d == use3D {
                            // Nothing reached vm.json, so the switch still shows the old value: turn it over, then back.
                            XCTAssertNotNil(session.applyExperimental3DToggle(use3D, publish: refused).message)
                            XCTAssertEqual(HvfDisplayDriverFlag.pending[saved.slug], waiting, "a failed save drops nothing")
                            XCTAssertNotNil(session.displayDriverFlagMessage)
                            XCTAssertNil(session.applyExperimental3DToggle(use3D, publish: publish).message)
                        }
                        XCTAssertNotNil(session.applyExperimental3DToggle(!use3D, publish: refused).message)
                        XCTAssertEqual(session.config.virtioGpu3d, use3D)
                        XCTAssertEqual(session.applyExperimental3DToggle(!use3D, publish: choiceSave).isOn, !use3D)
                        XCTAssertEqual(HvfDisplayDriverFlag.pending[saved.slug], driver ? .init(displayDriver: true) : nil)
                        XCTAssertEqual(session.displayDriverFlagMessage != nil, driver)

                        XCTAssertNil(HvfDisplayDriverFlag.saveIfStopped(session, publish: publish))
                        let latest = library.latestConfiguration(for: saved)
                        XCTAssertEqual(latest.experimental3DAllowed, !use3D, "the retry must not undo the Settings choice")
                        XCTAssertEqual(session.config.virtioGpu3d, !use3D)
                        XCTAssertEqual(latest.virtioDisplayDriverInstalled == true, driver)
                        XCTAssertNil(HvfDisplayDriverFlag.pending[saved.slug])
                        XCTAssertNil(session.displayDriverFlagMessage)
                    }
                }
            }
        }
    }

    /// Without the bundle's render server, DXMT, MoltenVK or ICD file the VM starts with its standard
    /// display (the 2D device when its driver is installed), never a 3D device that cannot draw.
    func testA3DStartFallsBackToTheStandardDisplayWithoutTheStack() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("3d-stack-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("BridgeVM.app/Contents/Resources")
        let files = HvfGraphics3DStack.files(repoRoot: resources)
        XCTAssertEqual(files.map { $0.path.replacingOccurrences(of: root.path + "/BridgeVM.app/Contents/", with: "") }, [
            "Helpers/virgl_render_server", "Frameworks/libdxmt-native.dylib", "Frameworks/libMoltenVK.dylib",
            "Resources/vulkan/icd.d/MoltenVK_icd.json"])
        let vm = VMConfig(id: "w3d", name: "w3d", displayName: "w3d", backendKind: "hvf-engine", bootMode: "windows-hvf",
            bundlePath: root.appendingPathComponent("w3d/bundle").path, runnerPath: "", launchSpecPath: "",
            handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "", guestName: "w3d", displayWidth: 1280,
            displayHeight: 800, installPending: false, experimental3DAllowed: true, virtioDisplayDriverInstalled: true)
        let launch = try XCTUnwrap(HvfEngineConfig.libraryVM(vm, rootURL: root))
        XCTAssertTrue(launch.virtioGpu3d)

        let fallback = launch.runnable3D(repoRoot: resources)
        XCTAssertFalse(fallback.virtioGpu3d)
        XCTAssertTrue(fallback.virtioGpu2d, "the standard display: the installed 2D driver's device")
        for (index, file) in files.enumerated() {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
            XCTAssertEqual(launch.runnable3D(repoRoot: resources).virtioGpu3d, index == files.count - 1, file.lastPathComponent)
        }
        XCTAssertEqual(launch.runnable3D(repoRoot: resources), launch)
    }

    /// The run that fell back says so in one sentence, until dismissed.
    func testAFallbackRunShowsOneSentenceUntilDismissed() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(); defer { f.clean() }
        let session = f.base.session()
        XCTAssertFalse(f.controller.config.virtioGpu3d)
        session.ownedController = f.controller
        XCTAssertNil(session.graphics3DNotice, "3D was not asked for")
        session.config.virtioGpu3d = true
        XCTAssertEqual(session.graphics3DNotice,
                       "This copy of BridgeVM doesn’t include 3D graphics, so Windows started with the standard display.")
        session.graphics3DNoticeDismissedRun = f.controller.identity.token
        XCTAssertNil(session.graphics3DNotice)
    }

    func testWindows3DStatusFollowsTheRendererAcrossProcessRecreation() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(); defer { f.clean() }
        var config = f.base.config; config.virtioGpu3d = true
        let session = f.base.session()
        session.config.virtioGpu3d = true
        session.process = f.process
        session.ownedController = HvfOwnedRunController(f.spawn(config), now: { 100 })
        let runLog = HvfSessionRunLog()
        func log(_ lines: String...) {
            for event in runLog.events(in: lines) { session.handle(event) }
        }
        let venus = "virtio-gpu: venus 3D backend enabled"
        let retry = "virtio-gpu: Neptune initialization failed (ret=-1); retrying without Neptune"
        let advertised = "virtio-gpu: D3D11 forwarding advertised"
        log(venus, retry, "BVAGENT CMD guest exit=0", advertised, "BVAGENT END guest")
        XCTAssertNil(session.graphics3DNotice)
        XCTAssertEqual(session.ownedRunGraphics, .requested, "Venus and a retry prove nothing about Direct3D")
        log("virtio-gpu: D3D11 forwarding not advertised; Vulkan only\r", venus, advertised)
        XCTAssertEqual(session.ownedRunGraphics, .vulkanOnly)
        XCTAssertEqual(session.graphics3DNotice, "BridgeVM offered Vulkan but not Direct3D 11; shut down Windows and start the VM again to retry Direct3D 11 forwarding.")
        session.graphics3DNoticeDismissedRun = session.ownedController?.identity.token
        XCTAssertNil(session.graphics3DNotice)
        log("PSCI SYSTEM_RESET: reboot 1/3")
        XCTAssertEqual(session.ownedRunGraphics, .vulkanOnly, "the same renderer is still running")
        log(HvfGuestResetRecord.processRecreation)
        XCTAssertEqual(session.ownedRunGraphics, .requested)
        log(advertised, venus)
        XCTAssertEqual(session.ownedRunGraphics, .d3d11Advertised)
        XCTAssertNil(session.graphics3DNotice)

        log(HvfGuestResetRecord.processRecreation, retry,
            "virtio-gpu: 3D graphics could not start (virgl_renderer_init failed: -1); using the standard display", advertised)
        XCTAssertEqual(session.graphics3DNotice, "3D graphics couldn’t start on this Mac, so Windows uses the standard display. Turn off 3D graphics in Settings to stop this message.")
        XCTAssertEqual(session.ownedRunGraphics, .standard)
        XCTAssertTrue(f.process.isRunning)
        session.resetObservedRuntimeState(clearEvents: true)
        XCTAssertNil(session.graphics3DNotice, "a new run starts afresh")
    }
}

final class HvfGraphics3DDriverTests: XCTestCase {
    private typealias Driver = HvfDisplayDriverInstall.Driver
    private let powershell = "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "

    private func decode(_ command: String) throws -> String {
        XCTAssertTrue(command.hasPrefix(powershell))
        let data = try XCTUnwrap(Data(base64Encoded: String(command.dropFirst(powershell.count))))
        return try XCTUnwrap(String(data: data, encoding: .utf16LittleEndian))
    }

    /// The pinned v0.6 release asset, every file its INF copies, and its own guest folder, so a 2D
    /// install and a 3D install never share a token, lock or download.
    func testViogpu3dIsThePinnedSignedReleaseWithItsOwnFolder() throws {
        let driver = Driver.viogpu3d
        XCTAssertEqual(driver.archiveURL, "https://github.com/utmapp/viogpu-wddm/releases/download/v0.6/viogpu3d-arm64x-signed.zip")
        XCTAssertEqual(driver.archiveBytes, 2_784_710)
        XCTAssertEqual(driver.archiveSHA256, "723131a1d0a8b7f01037b7efe3b6ac7b90f034734460885fba0edd7d8c75425f")
        XCTAssertEqual(driver.inf, "viogpu3d.inf")
        XCTAssertEqual(driver.service, "VioGpu3D")
        XCTAssertEqual(Set(driver.files), ["viogpu3d.inf", "viogpu3d.cat", "viogpu3d.sys", "neptune_umd.dll",
            "neptune_umd_arm64.dll", "neptune_umd_ec.dll", "neptune_umd_x86.dll", "vulkan_virtio.dll",
            "vulkan_virtio_arm64.dll", "vulkan_virtio_ec.dll", "virtio_icd.json", "vgpusrv.exe", "viogpuap.exe"])
        XCTAssertNotEqual(driver.folder, Driver.viogpudo.folder)

        let script = driver.script
        XCTAssertTrue(script.unicodeScalars.allSatisfy(\.isASCII))
        for expected in [
            "$dir = Join-Path $env:ProgramData 'BridgeVM\\display-driver-3d'",
            "$zip = Join-Path $dir 'viogpu3d.zip'",
            "while ((Get-ZipLength) -lt 2784710) {",
            "--connect-timeout 30 -C '-' --stderr $log -o $zip 'https://github.com/utmapp/viogpu-wddm/releases/download/v0.6/viogpu3d-arm64x-signed.zip'",
            "if ($hash -ne '723131a1d0a8b7f01037b7efe3b6ac7b90f034734460885fba0edd7d8c75425f') {",
            "$archive.GetEntry('drivers/viogpu3d/' + $name)",
            "pnputil.exe /add-driver (Join-Path $work 'viogpu3d.inf') /install",
            "$_.Service -eq 'VioGpu3D'",
            "-like ('*\\BridgeVM\\display-driver-3d\\install.ps1\" -Mode Run -Token ' + $Token)",
        ] { XCTAssertTrue(script.contains(expected), expected) }
        for other in ["display-driver'", "virtio-win.zip", "VioGpuDod", "viogpudo"] { XCTAssertFalse(script.contains(other), other) }

        for command in [driver.prepareCommand, driver.launchCommand, driver.pollCommand] {
            XCTAssertEqual(try HvfGuestCommand.normalizeShell(command).get(), command)
            XCTAssertTrue(command.utf8.count <= HvfClipboardPaste.maximumCommandCharacters, "\(command.utf8.count)")
        }
        XCTAssertTrue(try decode(driver.prepareCommand).contains("foreach ($path in $root, (Join-Path $root 'display-driver-3d')) {"))
        XCTAssertEqual(try decode(driver.pollCommand),
                       "& (Join-Path $env:ProgramData 'BridgeVM\\display-driver-3d\\install.ps1') -Mode Poll")
    }

    /// The 3D install's text names the 3D driver, and its outcome never sends viogpudo's cursor command.
    @MainActor
    func testThe3DInstallSpeaksOfThe3DDriverAndSkipsTheCursorCommand() async {
        let driver = Driver.viogpu3d
        var sent: [String] = []
        let outcome = await withCheckedContinuation { (done: CheckedContinuation<HvfDisplayDriverInstall.Outcome, Never>) in
            HvfDisplayDriverInstall.start(driver, runner: { command, _ in
                sent.append(command)
                return (command == driver.prepareCommand ? "BVDRIVER ready"
                        : "BVDRIVER result=installed detail=Red Hat VirtIO GPU 3D controller status=OK", 0)
            }, onInstalled: { _ in }) { done.resume(returning: $0) }
        }
        XCTAssertEqual(sent, [driver.prepareCommand, driver.launchCommand])
        XCTAssertEqual(outcome.message, "Installed the 3D driver.")
        guard case let .finished(failed) = HvfDisplayDriverInstall.progress(output: "BVDRIVER result=failed detail=x", code: 0, driver: driver)
        else { return XCTFail("a result line finishes the install") }
        XCTAssertEqual(failed.message, "Couldn’t install the 3D driver. Check that Windows can reach the internet, then choose Install 3D Driver again.")
    }

    @MainActor
    func testOnlyConfirmedRemovalChangesTheNextStart() async throws {
        for transition in ["disconnect", "cancel", "restart", "timeout", "confirmed", "absent"] {
            let fixture = try HvfRuntimeSessionStoreFixture()
            defer { fixture.clean() }
            var saved = fixture.config("removal-\(transition)")
            saved.experimental3DAllowed = true
            fixture.save(saved)
            let library = fixture.library(probe: HvfClipboardSyncProbe())
            let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
            session.connectionState = .connected(host: "guest")
            session.serviceStarted = true
            let result = await Task { @MainActor in
                await HvfGraphics3DDriverRemoval.run(session) { _, _ in
                    switch transition {
                    case "disconnect": session.serviceStarted = false
                    case "cancel": withUnsafeCurrentTask { $0?.cancel() }
                    case "restart": session.guestBootChanged(); session.serviceStarted = true
                    default: break
                    }
                    if transition == "timeout" { return ("Timed out waiting for the Windows command.", -1) }
                    if transition == "absent" { return ("BVDRIVER result=absent", 0) }
                    return ("BVDRIVER result=removed detail=oem7.inf", 0)
                }
            }.value
            let confirmed = transition == "confirmed" || transition == "absent"
            let expected: HvfGraphics3DDriverRemoval.Outcome = transition == "absent" ? .absent : confirmed ? .removed : .unconfirmed
            XCTAssertEqual(result, expected, transition)
            XCTAssertEqual(result.confirmed, confirmed, transition)
            session.markStopped()
            XCTAssertEqual(library.latestConfiguration(for: saved).experimental3DAllowed, !confirmed, transition)
        }
    }

    func testRemovalOutcomes() {
        typealias Removal = HvfGraphics3DDriverRemoval
        XCTAssertEqual(Removal.outcome(output: "BVDRIVER result=removed detail=oem7.inf; viogpudo pnputil exit 0\r\n"), .removed)
        XCTAssertEqual(Removal.outcome(output: "BVDRIVER result=absent detail=none"), .absent)
        XCTAssertEqual(Removal.outcome(output: "BVDRIVER result=failed detail=pnputil exit 5"), .failed)
        XCTAssertEqual(Removal.outcome(output: HvfAgentServiceGate.serviceNotStartedMessage), .failed)
        XCTAssertEqual(try HvfGuestCommand.normalizeShell(Removal.command).get(), Removal.command)
        XCTAssertTrue(Removal.command.utf8.count <= HvfClipboardPaste.maximumCommandCharacters)
        XCTAssertTrue(Removal.script.unicodeScalars.allSatisfy(\.isASCII))
    }

    private static let pwsh = ["/opt/homebrew/bin/pwsh", "/usr/local/bin/pwsh", "/usr/bin/pwsh"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    private func runPowerShell(_ script: URL, environment: [String: String] = [:]) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: Self.pwsh ?? "")
        process.arguments = ["-NoLogo", "-NoProfile", "-NonInteractive", "-File", script.path]
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardOutput = pipe; process.standardError = pipe
        try process.run(); process.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    /// The launch line's own PowerShell, run under PowerShell 7: it inflates the payload `set` carries
    /// into the driver's folder byte for byte, then runs its Launch mode (which ends in a failed result
    /// line here, where there is no Win32_Process).
    func testTheLaunchLineWritesTheInstallerItCarries() throws {
        try XCTSkipIf(Self.pwsh == nil, "PowerShell 7 is not installed")
        for driver in [Driver.viogpudo, Driver.viogpu3d] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("3d-launch-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appendingPathComponent("BridgeVM/" + driver.folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let parts = driver.launchCommand.components(separatedBy: "&& ")
            XCTAssertEqual(parts.count, 2)
            let launcher = root.appendingPathComponent("launch.ps1")
            try decode(parts[1]).write(to: launcher, atomically: true, encoding: .utf8)
            let output = try runPowerShell(launcher, environment: [
                "ProgramData": root.path, "BVDRIVER_INSTALLER": String(parts[0].dropFirst("set BVDRIVER_INSTALLER=".count))])
            let written = try Data(contentsOf: folder.appendingPathComponent("install.ps1"))
            XCTAssertEqual(written, Data(driver.script.utf8), driver.name)
            XCTAssertTrue(output.contains("BVDRIVER result=failed"), output)
        }
    }

    /// Runs the removal script under PowerShell 7 with pnputil, sc.exe and the service cmdlets stubbed
    /// over a fake %SystemRoot%: only packages whose INF adds VioGpu3D go, then viogpudo comes back from
    /// the driver store.
    func testRemovalDeletesOnlyTheViogpu3dPackagesThenReinstallsViogpudo() throws {
        try XCTSkipIf(Self.pwsh == nil, "PowerShell 7 is not installed")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("3d-removal-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func run(oemINFs: [String: String], storeHasViogpudo: Bool, pnputilExit: Int = 0) throws -> (output: String, calls: [String]) {
            try? FileManager.default.removeItem(at: root)
            let inf = root.appendingPathComponent("INF")
            try FileManager.default.createDirectory(at: inf, withIntermediateDirectories: true)
            for (name, text) in oemINFs { try text.write(to: inf.appendingPathComponent(name), atomically: true, encoding: .utf8) }
            if storeHasViogpudo {
                try FileManager.default.createDirectory(at: root.appendingPathComponent("System32/DriverStore/FileRepository/viogpudo.inf_arm64_1"),
                                                        withIntermediateDirectories: true)
            }
            let calls = root.appendingPathComponent("calls.txt")
            let stubs = """
                $env:SystemRoot = '\(root.path)'
                function pnputil.exe { Add-Content -LiteralPath '\(calls.path)' ('pnputil ' + ($args -join ' ')); $global:LASTEXITCODE = \(pnputilExit) }
                function sc.exe { Add-Content -LiteralPath '\(calls.path)' ('sc ' + ($args -join ' ')); $global:LASTEXITCODE = 0 }
                function Stop-Service { Add-Content -LiteralPath '\(calls.path)' 'stop vgpusrv' }
                function Get-Service { 'vgpusrv' }

                """
            let script = root.appendingPathComponent("remove.ps1")
            try (stubs + HvfGraphics3DDriverRemoval.script).write(to: script, atomically: true, encoding: .utf8)
            let output = try runPowerShell(script)
            let called = (try? String(contentsOf: calls, encoding: .utf8)) ?? ""
            return (output, called.split(whereSeparator: \.isNewline).map(String.init))
        }
        let viogpu3d = "[Version]\r\nProvider=%RHEL%\r\n[VioGpu3D_Inst.Services]\r\nAddService = VioGpu3D,0x00000002,VioGpu3D_Service_Inst\r\n"
        let viogpudo = "[Version]\r\n[VioGpu_Inst.Services]\r\nAddService = VioGpuDod, 0x00000002, VioGpu_Service_Inst\r\n"
        let store = root.appendingPathComponent("System32/DriverStore/FileRepository/viogpudo.inf_arm64_1/viogpudo.inf").path

        let removed = try run(oemINFs: ["oem5.inf": viogpu3d, "oem3.inf": viogpudo], storeHasViogpudo: true)
        XCTAssertEqual(HvfGraphics3DDriverRemoval.outcome(output: removed.output), .removed, removed.output)
        XCTAssertEqual(removed.calls, ["stop vgpusrv", "pnputil /delete-driver oem5.inf /uninstall /force", "sc delete vgpusrv",
                                       "pnputil /add-driver \(store) /install"])

        let basic = try run(oemINFs: ["oem5.inf": viogpu3d], storeHasViogpudo: false)
        XCTAssertEqual(HvfGraphics3DDriverRemoval.outcome(output: basic.output), .removed, basic.output)
        XCTAssertEqual(basic.calls.last, "pnputil /scan-devices")

        let absent = try run(oemINFs: ["oem3.inf": viogpudo], storeHasViogpudo: true)
        XCTAssertEqual(HvfGraphics3DDriverRemoval.outcome(output: absent.output), .absent, absent.output)
        XCTAssertEqual(absent.calls, [])

        let failed = try run(oemINFs: ["oem5.inf": viogpu3d], storeHasViogpudo: true, pnputilExit: 5)
        XCTAssertEqual(HvfGraphics3DDriverRemoval.outcome(output: failed.output), .failed, failed.output)
        XCTAssertEqual(failed.calls, ["stop vgpusrv", "pnputil /delete-driver oem5.inf /uninstall /force"])
    }
}
