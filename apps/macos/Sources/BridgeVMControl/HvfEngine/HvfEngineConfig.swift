import Foundation

struct HvfEngineConfig: Equatable {
    /// Matches the typed product runtime's launch-manifest CPU contract.
    static let supportedCPURange = 1...64
    /// The largest shared-folder file the runtime copies, either way (`--agent-share-max-kb`):
    /// 16 GiB. Files over 8 MiB move in pieces, so this bounds no memory.
    static let shareMaxKiB = 16 * 1024 * 1024

    var targetDiskPath: String
    var uefiVarsPath: String
    var evidenceDir: String
    var runLogURL: URL { URL(fileURLWithPath: evidenceDir).appendingPathComponent("run.log") }
    /// Per-boot diagnostic watchdog. `nil` is the normal app mode: the VM stays
    /// alive until the guest or user requests shutdown.
    var watchdogMs: Int?
    var ramMiB: Int
    var smpCpus: Int
    var clipboardSync: Bool
    var shareHostDir: String?
    var shareGuestDir: String?
    var virtioNet: Bool
    /// Attach the Intel HDA audio device and play the guest's sound through the
    /// Mac speakers via CoreAudio. On by default for parity with a real machine.
    var audioEnabled: Bool = true
    /// The user's experimental 3D: the virtio-gpu 3D device (PCI 1AF4:1050, Venus) for the signed
    /// viogpu3d driver. Off, the display is ramfb (plus `virtioGpu2d`).
    var virtioGpu3d: Bool
    /// Attach the 2D virtio-gpu display device (PCI 1AF4:1050) for a guest with
    /// the signed virtio-win display driver; ramfb stays. `virtioGpu3d` wins.
    var virtioGpu2d: Bool = false
    var nvmeBufferedIO: Bool
    /// The user's opt-in: every guest flush waits for F_FULLFSYNC instead of
    /// the ordered default (F_BARRIERFSYNC, durable within about a second).
    var durableDiskWrites: Bool = false
    /// Windows runs on a copy of its disk that goes when it shuts down (HvfRollback.swift).
    var rollback: Bool = false
    /// A second Windows display in a window of its own (HvfSecondDisplay.swift).
    var secondDisplay: Bool = false
    /// The user's microphone setting. It reaches the VM only with macOS's permission
    /// (HvfMicrophoneSetting.swift); otherwise the guest has no microphone.
    var microphoneEnabled: Bool = false
    /// The user's TCP port forwards (HvfPortForwards.swift); only with `virtioNet`.
    var portForwards: [HvfPortForward] = []
    /// The user's data disks, as paths (HvfDataDisks.swift).
    var dataDisks: [String] = []
    /// The user's Windows display resolution ("WxH"); nil lets the VMM keep the
    /// firmware's resolution or add its 1280x800 default.
    var guestResolution: String? = nil
    /// The refresh rate of the Mac screen the VM window opens on, read at each start, never saved.
    /// With 3D the virtio display's EDID offers it and the 3D driver paces Windows at it; the 2D
    /// display and nil keep the VMM's 120 Hz EDID.
    var displayRefreshHz: Int? = nil
    /// The user's opt-in, as vm.json holds it: nil never set, true on, false off again. On, a HiDPI
    /// screen's 2D virtio display asks for the window's backing pixels at the screen's scale; once set,
    /// every request names the Windows scale (HvfDisplayResizeRequest). The app alone applies it.
    var retinaResolution: Bool? = nil
    /// How the live display maps the Command key (HvfHostKeyChord.swift); host-side only.
    var commandKeyMode: HvfCommandKeyMode = .mac
    var ctlFilePath: String
    /// Product vTPM state stays in the VM bundle but is encrypted by swtpm with
    /// a device-local Keychain key delivered over an inherited file descriptor.
    var vtpmStateDir: String? = nil
    var swtpmBin: String = VTPMStateSecurity.defaultSwtpmCommand()
    var vtpmKeyID: String? = nil
    var libraryContext: HvfLibraryLaunchContext? = nil

    /// Retina resolution needs the 2D virtio display: the signed display driver with 3D off.
    var offersRetinaResolution: Bool { virtioGpu2d && !virtioGpu3d }
    /// Only the 2D display driver runs a second display.
    var usesSecondDisplay: Bool { secondDisplay && virtioGpu2d && !virtioGpu3d }
    var requestsRetinaResolution: Bool { retinaResolution == true && offersRetinaResolution }
    /// HvfDisplayResizeRequest's `retina`: nil for a VM that never set it, otherwise whether it draws at Retina.
    var retinaResizeSetting: Bool? { retinaResolution == nil ? nil : requestsRetinaResolution }

    /// Versioned launch manifest consumed by bridgevm-hvf-runtime (`hvf-runner --launch-spec`). Field names and the
    /// version constant are that crate's contract; drift fails its parser.
    /// Encoded alongside wrapperArguments() until the runtime owns the full
    /// lifecycle -- the manifest is the product path, the wrapper the
    /// evidence-harness path (PLAN.md R1).
    func launchManifestJSON() -> String {
        func quoted(_ value: String) -> String {
            // A folder name may hold a quote, a backslash or a control character.
            var out = "\""
            for scalar in value.unicodeScalars {
                switch scalar {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
                default: out.unicodeScalars.append(scalar)
                }
            }
            return out + "\""
        }
        return """
        {"version": 1, "disk": \(quoted(targetDiskPath)), \
        "uefi_vars": \(quoted(uefiVarsPath)), \
        "ram_mib": \(ramMiB), "vcpus": \(smpCpus)}
        """
    }

    /// The default vector remains the legacy launch contract; owned mode frames stdin/stdout.
    /// `agentAssetsDir`: the app's guest agent files, installed over an older agent in a library VM.
    func runnerArguments(manifestPath: String, runnerPath: String, firmwareCodePath: String, probePath: String, ownedRuntime: Bool = false,
                         agentAssetsDir: String? = nil,
                         microphone: any HvfMicrophonePermission = HvfSystemMicrophonePermission()) -> [String] {
        var args = [
            runnerPath,
            "--launch-spec", manifestPath,
            "--helper", probePath,
            "--helper-firmware", firmwareCodePath,
            "--helper-agent-control", ctlFilePath,
            "--helper-evidence-dir", evidenceDir
        ]
        if let tools = HvfGuestTools.attachment(self) {
            args.append(contentsOf: ["--helper-guest-tools", tools])
        }
        for disk in dataDisks { args.append(contentsOf: ["--helper-data-disk", disk]) }
        if let libraryContext {
            args.append(contentsOf: ["--helper-suspend-state", HvfSuspend.stateURL(bundlePath: libraryContext.config.bundlePath).path])
            if rollback {
                args.append(contentsOf: ["--helper-rollback-dir", HvfRollback.directory(bundlePath: libraryContext.config.bundlePath).path])
            }
        }
        if let watchdogMs {
            args.append(contentsOf: ["--watchdog-ms", String(watchdogMs)])
        }
        // Venus, with the 3D stack hvf-runner finds beside itself (VenusStack::find).
        if virtioGpu3d {
            args.append(contentsOf: ["--virtio-gpu-3d", "--virtio-gpu-device-id", "1050"])
        } else if virtioGpu2d {
            args.append("--virtio-gpu")
            if secondDisplay { args.append("--helper-second-display") }
        }
        if nvmeBufferedIO { args.append("--nvme-buffered-io") }
        if durableDiskWrites { args.append("--nvme-durable-flush") }
        if let guestResolution { args.append(contentsOf: ["--guest-resolution", guestResolution]) }
        // Only the 3D driver paces Windows at the EDID's rate. The 2D display keeps today's EDID:
        // Windows keys saved display settings by it, and a large window loses its preferred mode.
        if virtioGpu3d, let displayRefreshHz {
            args.append(contentsOf: ["--helper-display-refresh-hz", String(displayRefreshHz)])
        }
        if virtioNet { args.append("--virtio-net") }
        if virtioNet {
            for forward in portForwards { args.append(contentsOf: ["--net-forward", "\(forward.host):\(forward.guest)"]) }
        }
        if audioEnabled { args.append("--helper-hda") }
        if audioEnabled && microphoneEnabled && microphone.status == .authorized { args.append("--helper-hda-microphone") }
        if let libraryContext, let agentAssetsDir {
            args.append(contentsOf: HvfAgentUpdate.runnerArguments(bundlePath: libraryContext.config.bundlePath, assetsDir: agentAssetsDir))
        }
        if clipboardSync { args.append("--agent-clipboard-sync") }
        if let host = shareHostDir, let guest = shareGuestDir, !host.isEmpty, !guest.isEmpty {
            args.append(contentsOf: [
                "--agent-share-host", host,
                "--agent-share-guest", guest,
                "--agent-share-ms", "2000",
                "--agent-share-max-kb", String(HvfEngineConfig.shareMaxKiB)
            ])
        }
        if let vtpmStateDir {
            args.append(contentsOf: [
                "--helper-vtpm-state", vtpmStateDir,
                "--helper-swtpm-bin", swtpmBin
            ])
            if !ownedRuntime { args.append("--helper-vtpm-key-stdin") }
        }
        if ownedRuntime { args.append("--owned-runtime-stdio") }
        if ownedRuntime && libraryContext?.e2eHostDiagnosticStopAdmitted == true { args.append("--helper-host-diagnostic-stop") }
        return args
    }

    func wrapperArguments(microphone: any HvfMicrophonePermission = HvfSystemMicrophonePermission()) -> [String] {
        var args = [
            "scripts/run-hvf-windows-installed-boot.sh",
            "--target", targetDiskPath,
            "--vars", uefiVarsPath,
            "--evidence-dir", evidenceDir
        ]
        if let watchdogMs {
            args.append(contentsOf: ["--watchdog-ms", String(watchdogMs)])
        } else {
            args.append("--no-watchdog")
        }
        args.append(contentsOf: [
            "--ram-mib", String(ramMiB),
            "--smp-cpus", String(smpCpus),
            "--release",
            "--skip-build",
            "--agent-service-control", ctlFilePath,
            "--agent-service-command", "whoami",
            // The display window reads only display.fb; the PPM export was a
            // per-interval checksum and re-encode nobody read. Without 3D a ramfb
            // thread fills display.fb at ~30 fps; 100 ms still paces readback.
            "--display-export-ms", "100",
            "--ramfb-display-export-ms", "33",
            "--display-export-fb", "\(evidenceDir)/display.fb",
            "--enable-xhci",
            "--input-control", "\(evidenceDir)/input.ctl"
        ])
        if let vtpmStateDir {
            args.append(contentsOf: [
                "--vtpm-state-dir", vtpmStateDir,
                "--swtpm-bin", swtpmBin,
                "--swtpm-key-stdin"
            ])
        }
        if clipboardSync {
            args.append("--agent-clipboard-sync")
        }
        if let host = shareHostDir, let guest = shareGuestDir, !host.isEmpty, !guest.isEmpty {
            args.append(contentsOf: [
                "--agent-share-host", host,
                "--agent-share-guest", guest,
                "--agent-share-ms", "2000",
                "--agent-share-max-kb", String(HvfEngineConfig.shareMaxKiB)
            ])
        }
        if virtioNet {
            args.append("--virtio-net")
        }
        if audioEnabled {
            args.append("--hda-coreaudio")
        }
        if audioEnabled && microphoneEnabled && microphone.status == .authorized {
            args.append("--hda-microphone")
        }
        if nvmeBufferedIO {
            args.append("--nvme-buffered-io")
        }
        if durableDiskWrites {
            args.append("--nvme-durable-flush")
        }
        if let guestResolution {
            args.append(contentsOf: ["--guest-resolution", guestResolution])
        }
        // The wrapper's 3D protocol defaults to Venus.
        if virtioGpu3d {
            args.append(contentsOf: ["--virtio-gpu-3d", "--virtio-gpu-device-id", "1050"])
        } else if virtioGpu2d {
            args.append("--virtio-gpu")
        }
        return args
    }

    /// This start's display: the user's 3D only when this copy of BridgeVM has the 3D stack, so
    /// that a 3D device that can't draw never starts; otherwise the standard display.
    func runnable3D(repoRoot: URL) -> HvfEngineConfig {
        guard virtioGpu3d, !HvfGraphics3DStack.available(repoRoot: repoRoot) else { return self }
        var config = self
        config.virtioGpu3d = false
        if let saved = libraryContext?.config { config.virtioGpu2d = saved.virtioDisplayDriverInstalled == true }
        return config
    }
}

/// The host side of experimental 3D: the render server, DXMT, MoltenVK and its Vulkan ICD file, where
/// hvf-runner looks for them (VenusStack::find in bridgevm-hvf-runtime). In the app that is the bundle
/// (`repoRoot` is its Contents/Resources); in a development checkout, ~/BridgeVM/3d/prefix, since
/// the app hands hvf-runner no BRIDGEVM_* variables.
enum HvfGraphics3DStack {
    static let unavailableNotice = "This copy of BridgeVM doesn’t include 3D graphics, so Windows started with the standard display."
    /// run.log's line when the VMM could not start 3D and runs the standard display (gpu_device_setup.rs).
    static let fallbackPrefix = "virtio-gpu: 3D graphics could not start"
    static let fallbackNotice = "3D graphics couldn’t start on this Mac, so Windows uses the standard display. Turn off 3D graphics in Settings to stop this message."

    static func files(repoRoot: URL) -> [URL] {
        let contents = repoRoot.standardizedFileURL.deletingLastPathComponent()
        if repoRoot.standardizedFileURL.lastPathComponent == "Resources", contents.lastPathComponent == "Contents" {
            return ["Helpers/virgl_render_server", "Frameworks/libdxmt-native.dylib", "Frameworks/libMoltenVK.dylib",
                    "Resources/vulkan/icd.d/MoltenVK_icd.json"].map { contents.appendingPathComponent($0) }
        }
        let prefix = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("BridgeVM/3d/prefix")
        return ["libexec/virgl_render_server", "lib/libdxmt-native.dylib", "lib/libMoltenVK.dylib",
                "share/vulkan/icd.d/MoltenVK_icd.json"].map { prefix.appendingPathComponent($0) }
    }

    static func available(repoRoot: URL) -> Bool {
        files(repoRoot: repoRoot).allSatisfy { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
    }
}

enum HvfWindowsReadinessScope: String, Equatable {
    case launch
    case release
}

struct HvfWindowsReadinessIssue: Identifiable, Equatable {
    let code: String
    let scope: HvfWindowsReadinessScope
    let summary: String

    var id: String { "\(scope.rawValue):\(code)" }
}

struct HvfWindowsReadinessReport: Equatable {
    let issues: [HvfWindowsReadinessIssue]
    let productLimitations: [String]

    var launchReady: Bool { !issues.contains { $0.scope == .launch } }
    var launchBlockers: [HvfWindowsReadinessIssue] { issues.filter { $0.scope == .launch } }
    var releaseBlockers: [HvfWindowsReadinessIssue] { issues.filter { $0.scope == .release } }
}

extension HvfEngineConfig {
    /// Fail-closed launch checks plus deliberately separate product-release
    /// blockers, which only `bridgevm app readiness` reports. A development VM
    /// may launch without claiming that the custom Windows HVF path is production ready.
    func readiness(
        repoRoot: URL,
        fileManager: FileManager = .default
    ) -> HvfWindowsReadinessReport {
        var issues = libraryContext?.readinessIssues ?? []
        func launch(_ code: String, _ summary: String) {
            issues.append(.init(code: code, scope: .launch, summary: summary))
        }
        func release(_ code: String, _ summary: String) {
            issues.append(.init(code: code, scope: .release, summary: summary))
        }

        var isDirectory: ObjCBool = false
        if !fileManager.fileExists(atPath: targetDiskPath, isDirectory: &isDirectory)
            || isDirectory.boolValue {
            launch("target-disk-missing", "BridgeVM can’t find the Windows disk.")
        } else {
            if !fileManager.isReadableFile(atPath: targetDiskPath)
                || !fileManager.isWritableFile(atPath: targetDiskPath) {
                launch("target-disk-access", "BridgeVM needs read and write access to the Windows disk.")
            }
            let diskBytes = (try? fileManager.attributesOfItem(atPath: targetDiskPath)[.size] as? NSNumber)?.uint64Value ?? 0
            if diskBytes == 0 {
                launch("target-disk-empty", "The Windows disk is empty.")
            }
        }

        isDirectory = false
        if !fileManager.fileExists(atPath: uefiVarsPath, isDirectory: &isDirectory) || isDirectory.boolValue {
            launch("uefi-vars-missing", "BridgeVM can’t find the Windows boot settings file.")
        } else {
            if !fileManager.isReadableFile(atPath: uefiVarsPath)
                || !fileManager.isWritableFile(atPath: uefiVarsPath) {
                launch("uefi-vars-access", "BridgeVM needs read and write access to the Windows boot settings file.")
            }
            let varsBytes = (try? fileManager.attributesOfItem(atPath: uefiVarsPath)[.size] as? NSNumber)?.uint64Value ?? 0
            if varsBytes != 64 * 1024 * 1024 {
                launch("uefi-vars-size", "The Windows boot settings file must be exactly 64 MiB.")
            }
        }

        // The code (in `bridgevm app readiness --json` and the start log) names which component.
        let reinstall = "A BridgeVM component is missing or damaged. Reinstall BridgeVM."
        let wrapper = repoRoot.appendingPathComponent("scripts/run-hvf-windows-installed-boot.sh")
        if !fileManager.isExecutableFile(atPath: wrapper.path) {
            launch("boot-wrapper-missing", reinstall)
        }
        let runner = repoRoot.appendingPathComponent("target/release/examples/hvf_gic_boot_probe")
        if !fileManager.isExecutableFile(atPath: runner.path) {
            launch("signed-runner-missing", reinstall)
        }

        if !(1024...65_536).contains(ramMiB) {
            launch("ram-range", "Set memory between 1 GB and 64 GB.")
        }
        if !Self.supportedCPURange.contains(smpCpus) {
            launch("cpu-range", "Choose 1 to 64 CPUs in VM settings. It’s set to \(smpCpus) now.")
        }
        if let watchdogMs, watchdogMs <= 0 {
            launch("watchdog-range", "Set the diagnostic watchdog to a positive duration.")
        }

        isDirectory = false
        if fileManager.fileExists(atPath: evidenceDir, isDirectory: &isDirectory), !isDirectory.boolValue {
            launch("evidence-not-directory", "Choose a directory for diagnostic evidence. The current path points to a file.")
        }
        if ctlFilePath == targetDiskPath || ctlFilePath == uefiVarsPath {
            launch("control-path-collision", "Use a separate guest control file from the Windows disk and UEFI variables.")
        }
        if let vtpmStateDir {
            if vtpmStateDir == targetDiskPath || vtpmStateDir == uefiVarsPath
                || vtpmStateDir == evidenceDir || vtpmStateDir == ctlFilePath {
                launch("vtpm-path-collision", "Choose a separate vTPM state directory from the disk, UEFI variables, diagnostic evidence and guest control file.")
            }
            if vtpmKeyID?.isEmpty != false {
                launch("vtpm-key-id", "BridgeVM couldn’t identify this VM’s TPM. Restore the VM settings from a backup.")
            }
            if !VTPMStateSecurity.executableAvailable(swtpmBin, fileManager: fileManager) {
                launch("swtpm-missing", reinstall)
            } else if let rejection = HelperCodeSignature.validate(
                helperPath: swtpmBin,
                appTeam: HelperCodeSignature.readTeamIdentifier(
                    ofBinaryAt: Bundle.main.executableURL?.path ?? ""
                ),
                fileManager: fileManager
            ) {
                // A bundled path is not evidence: an app bundle is a directory
                // the user can write to, so the helper can be replaced after
                // install. The signature is what cannot be.
                NSLog("TPM component signature check failed: %@", rejection.message)
                launch("swtpm-signature", reinstall)
            }
            isDirectory = false
            if fileManager.fileExists(atPath: vtpmStateDir, isDirectory: &isDirectory),
               !isDirectory.boolValue {
                launch("vtpm-state-not-directory", "Choose a directory for vTPM state. The current path points to a file.")
            }
        }
        switch (shareHostDir, shareGuestDir) {
        case (nil, nil): break
        case let (.some(host), .some(guest)):
            // A missing or unreachable folder (an unplugged drive, a deleted folder) starts the VM with
            // the share: the runtime shares the folder once it appears, and the app says so
            // (missingShareFolder). Not a relative one: the runtime resolves it from another directory
            // than this check does, so the folder it would wait for is not this one.
            if guest.isEmpty || !host.hasPrefix("/") {
                launch("share-invalid", "Choose the shared folder again in Settings.")
            }
        default:
            launch("share-incomplete", "Choose both the Mac folder and the Windows folder for the shared folder.")
        }

        issues.append(contentsOf: Self.permanentReleaseBlockers)
        if virtioGpu3d {
            release("gpu-live-receipt", "The final signed ARM64 viogpu3d driver still needs a trace from an actual title with a single driver generation bound and device status OK.")
        }
        return HvfWindowsReadinessReport(
            issues: issues,
            productLimitations: Self.productLimitations
        )
    }

    /// v1 deliberately exposes stop/start instead of presenting the probe's
    /// single-vCPU checkpoint experiment as a durable suspend contract.
    private static let productLimitations = [
        "BridgeVM can pause Windows but can’t save it to resume later. Shut down Windows when you’re finished."
    ]

    private static let permanentReleaseBlockers: [HvfWindowsReadinessIssue] = [
        .init(code: "secure-boot-live-receipt", scope: .release,
              summary: "The encrypted vTPM path still needs Windows TPM, PPI and measured boot logs, along with verification of the Secure Boot key lifecycle."),
        .init(code: "production-driver-signing", scope: .release,
              summary: "Windows ARM64 drivers still need production signing and a verified update path."),
    ]
}
