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
    /// An experimental Linux VM (HvfLinuxGuest): no guest agent, on one virtio display.
    var linuxGuest = false
    /// The Linux installer ISO, read-only; the firmware starts the disk first.
    var installerISO: String? = nil

    /// Retina resolution needs the 2D virtio display: the signed display driver with 3D off.
    var offersRetinaResolution: Bool { virtioGpu2d && !virtioGpu3d && !linuxGuest }
    /// Only the 2D display driver runs a second display.
    var usesSecondDisplay: Bool { secondDisplay && offersRetinaResolution }
    var requestsRetinaResolution: Bool { retinaResolution == true && offersRetinaResolution }
    /// HvfDisplayResizeRequest's `retina`: nil for a VM that never set it, otherwise whether it draws at Retina.
    var retinaResizeSetting: Bool? { retinaResolution == nil ? nil : requestsRetinaResolution }

    /// The manifest hvf-runner reads (`LaunchManifest` in bridgevm-hvf-runtime).
    func launchManifestJSON() throws -> Data {
        struct Manifest: Encodable {
            let version = 1
            let disk: String, uefi_vars: String, ram_mib: Int, vcpus: Int
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Manifest(
            disk: targetDiskPath, uefi_vars: uefiVarsPath, ram_mib: ramMiB, vcpus: smpCpus))
    }

    /// `agentAssetsDir`: the app's guest agent files, installed over an older agent in a library VM.
    func runnerArguments(manifestPath: String, runnerPath: String, firmwareCodePath: String, probePath: String,
                         agentAssetsDir: String? = nil,
                         microphone: any HvfMicrophonePermission = HvfSystemMicrophonePermission()) -> [String] {
        var args = [
            runnerPath,
            "--launch-spec", manifestPath,
            "--helper", probePath,
            "--helper-firmware", firmwareCodePath
        ]
        args.append(contentsOf: ["--helper-agent-control", ctlFilePath])
        if linuxGuest { args.append("--helper-linux-guest") }
        args.append(contentsOf: ["--helper-evidence-dir", evidenceDir])
        if linuxGuest, let installerISO { args.append(contentsOf: ["--helper-installer-iso", installerISO]) }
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
            if usesSecondDisplay { args.append("--helper-second-display") }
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
        if !linuxGuest, let libraryContext, let agentAssetsDir {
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
        }
        args.append("--owned-runtime-stdio")
        if libraryContext?.e2eHostDiagnosticStopAdmitted == true { args.append("--helper-host-diagnostic-stop") }
        return args
    }

    /// This start's display: the user's 3D only when this copy of BridgeVM has the 3D stack, so
    /// that a 3D device that can't draw never starts; otherwise the standard display.
    func runnable3D(repoRoot: URL) -> HvfEngineConfig {
        guard virtioGpu3d, !HvfGraphics3DStack.available(repoRoot: repoRoot) else { return self }
        var config = self
        config.virtioGpu3d = false
        if let saved = libraryContext?.config { config.virtioGpu2d = saved.isLinux || saved.virtioDisplayDriverInstalled == true }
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

    var launchReady: Bool { !issues.contains { $0.scope == .launch } }
    var launchBlockers: [HvfWindowsReadinessIssue] { issues.filter { $0.scope == .launch } }
    var releaseBlockers: [HvfWindowsReadinessIssue] { issues.filter { $0.scope == .release } }
}

extension HvfEngineConfig {
    /// Launch checks, plus deliberately separate product-release blockers, which only `bridgevm app readiness`
    /// reports. Each summary is the sentence the app and the CLI show: what is wrong, then what to do. The first
    /// one is shown for a start, so what the user can fix comes before a reinstall.
    func readiness(
        repoRoot: URL,
        fileManager: FileManager = .default
    ) -> HvfWindowsReadinessReport {
        var issues = libraryContext?.readinessIssues ?? []
        func launch(_ code: String, _ summary: String) {
            issues.append(.init(code: code, scope: .launch, summary: summary))
        }
        func isFile(_ path: String) -> Bool {
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        func writable(_ path: String) -> Bool {
            fileManager.isReadableFile(atPath: path) && fileManager.isWritableFile(atPath: path)
        }
        func bytes(_ path: String) -> UInt64 {
            (try? fileManager.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value ?? 0
        }
        let allow = "In Finder, select it, choose File › Get Info and give yourself Read & Write access."

        if !isFile(targetDiskPath) {
            launch("target-disk-missing", "BridgeVM can’t find this VM’s disk file. Reconnect the drive it’s on, or put “\((targetDiskPath as NSString).lastPathComponent)” back where it was, then start the VM again.")
        } else {
            if !writable(targetDiskPath) {
                launch("target-disk-access", "BridgeVM isn’t allowed to read and change this VM’s disk file. \(allow)")
            }
            if bytes(targetDiskPath) == 0 {
                launch("target-disk-empty", "This VM’s disk file is empty. Replace it with a backup copy, or create a new VM.")
            }
        }
        if !isFile(uefiVarsPath) {
            launch("uefi-vars-missing", "This VM’s startup settings file, “\((uefiVarsPath as NSString).lastPathComponent)”, is missing. Put a backup copy back in the VM’s metadata folder.")
        } else {
            if !writable(uefiVarsPath) {
                launch("uefi-vars-access", "BridgeVM isn’t allowed to read and change this VM’s startup settings file. \(allow)")
            }
            if bytes(uefiVarsPath) != VMLibrary.windowsHVFVarsBytes {
                launch("uefi-vars-size", "This VM’s startup settings file, “\((uefiVarsPath as NSString).lastPathComponent)”, is damaged. Replace it with a backup copy.")
            }
        }
        if !(1024...65_536).contains(ramMiB) {
            launch("ram-range", "This VM’s memory is set to \(ramMiB) MB. In Settings, choose 1 GB to 64 GB.")
        }
        if !Self.supportedCPURange.contains(smpCpus) {
            launch("cpu-range", "This VM is set to \(smpCpus) CPUs. In Settings, choose 1 to 64 CPUs.")
        }
        // A missing or unreachable folder (an unplugged drive, a deleted folder) starts the VM with
        // the share: the runtime shares the folder once it appears, and the app says so
        // (missingShareFolder). Not a relative one: the runtime resolves it from another directory
        // than this check does, so the folder it would wait for is not this one.
        if shareHostDir != nil || shareGuestDir != nil,
           shareHostDir?.hasPrefix("/") != true || shareGuestDir?.isEmpty != false {
            launch("share-invalid", "This VM’s shared folder isn’t set up completely. In Settings, choose the folder again or turn off Share a folder.")
        }
        // Advanced Controls takes any path for these.
        if isFile(evidenceDir) || [targetDiskPath, uefiVarsPath].contains(ctlFilePath)
            || vtpmStateDir.map({ [targetDiskPath, uefiVarsPath, evidenceDir, ctlFilePath].contains($0) }) == true {
            launch("start-paths", "Two of this start’s paths are the same, or the evidence folder is a file. Choose other paths in Advanced Controls.")
        }
        // The code (in `bridgevm app readiness --json` and the start log) names which component.
        let reinstall = "A part of BridgeVM is missing or damaged. Reinstall BridgeVM; your VMs stay."
        let release = repoRoot.appendingPathComponent("target/release")
        if !["hvf-runner", "examples/hvf_gic_boot_probe"].allSatisfy({
            fileManager.isExecutableFile(atPath: release.appendingPathComponent($0).path)
        }) {
            launch("signed-runner-missing", reinstall)
        }
        if vtpmStateDir != nil {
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
        }

        issues.append(contentsOf: Self.permanentReleaseBlockers)
        if virtioGpu3d {
            issues.append(.init(code: "gpu-live-receipt", scope: .release, summary: "The final signed ARM64 viogpu3d driver still needs a trace from an actual title with a single driver generation bound and device status OK."))
        }
        return HvfWindowsReadinessReport(issues: issues)
    }

    private static let permanentReleaseBlockers: [HvfWindowsReadinessIssue] = [
        .init(code: "secure-boot-live-receipt", scope: .release,
              summary: "The encrypted vTPM path still needs Windows TPM, PPI and measured boot logs, along with verification of the Secure Boot key lifecycle."),
        .init(code: "production-driver-signing", scope: .release,
              summary: "Windows ARM64 drivers still need production signing and a verified update path."),
    ]
}
