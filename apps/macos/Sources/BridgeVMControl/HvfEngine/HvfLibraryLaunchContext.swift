import Foundation

struct HvfLibraryLaunchContext: Equatable {
    let config: VMConfig
    let rootURL: URL
    var e2eHostDiagnosticStopAdmitted: Bool = false


}

extension VMConfig {
    /// The RAM and CPUs a library HVF start uses; vm.json may leave them out.
    var hvfRAMMiB: Int { memMiB ?? 6144 }
    var hvfCPUs: Int { cpuCount ?? 4 }
}
extension HvfEngineConfig {
    /// The 2D virtio-gpu rides on a guest with the signed display driver and 3D off. vm.json's
    /// `experimental3DAllowed` is the user's "Use 3D graphics (experimental)" choice.
    static func virtioGpu2d(for config: VMConfig) -> Bool {
        config.isLinux || config.virtioDisplayDriverInstalled == true && config.experimental3DAllowed != true
    }

    static func libraryVM(_ config: VMConfig, rootURL: URL = VMLibrary.root, e2eHostDiagnosticStopAdmitted: Bool = false) -> HvfEngineConfig? {
        guard config.engineKind == .hvfEngine else { return nil }
        // A VM whose unattended install has not completed has no bootable disk
        // yet; the detail view routes it to the install panel instead.
        if config.installPending == true { return nil }
        let evidenceDir = config.bundlePath + "/logs/hvf"
        let linux = config.isLinux
        return HvfEngineConfig(
            targetDiskPath: config.diskPath ?? (config.bundlePath + "/disks/hvf-target.raw"),
            uefiVarsPath: config.bundlePath + "/metadata/hvf-vars.fd",
            evidenceDir: evidenceDir,
            watchdogMs: nil,
            ramMiB: config.hvfRAMMiB,
            smpCpus: config.hvfCPUs,
            clipboardSync: config.sharesClipboard,
            shareHostDir: config.shareHostPath,
            shareGuestDir: config.shareGuestPath,
            shareToWindowsOnly: config.windowsCopyFolder != nil,
            virtioNet: config.networkEnabled ?? true,
            virtioGpu3d: config.experimental3DAllowed ?? false,
            virtioGpu2d: Self.virtioGpu2d(for: config),
            nvmeBufferedIO: false,
            durableDiskWrites: config.durableDiskWritesEnabled ?? false,
            rollback: config.rollbackEnabled ?? false,
            secondDisplay: config.secondDisplayEnabled ?? false,
            gamepadEnabled: config.gamepadEnabled ?? false,
            nestedVirtualization: linux && config.nestedVirtualizationEnabled == true,
            cameraEnabled: config.cameraEnabled ?? false,
            microphoneEnabled: config.microphoneEnabled ?? false,
            portForwards: HvfPortForwards.saved(config.portForwards),
            dataDisks: HvfDataDisks.names(config.dataDisks).map { HvfDataDisks.url($0, bundlePath: config.bundlePath).path },
            guestResolution: config.guestResolution,
            retinaResolution: config.retinaResolution,
            commandKeyMode: HvfCommandKeyMode(saved: config.commandKeyMode),
            ctlFilePath: config.bundlePath + "/metadata/hvf.ctl",
            vtpmStateDir: linux ? nil : config.bundlePath + "/metadata/vtpm",
            vtpmKeyID: config.slug,
            libraryContext: HvfLibraryLaunchContext(config: config, rootURL: rootURL, e2eHostDiagnosticStopAdmitted: e2eHostDiagnosticStopAdmitted),
            linuxGuest: linux,
            installerISO: linux ? config.isoPath : nil
        )
    }
}

extension HvfLibraryLaunchContext {
    var readinessIssues: [HvfWindowsReadinessIssue] {
        var issues: [HvfWindowsReadinessIssue] = []
        if VMRelocationJournal.isPending(config, rootURL: rootURL) {
            issues.append(.init(code: "relocation-pending", scope: .launch,
                summary: "This VM’s last move didn’t finish. Refresh the library to see its two folders and check them in Finder."))
        }
        return issues
    }
}
