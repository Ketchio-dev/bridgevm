import Foundation

// MARK: - Install request (persisted per VM bundle)

/// A pending Windows HVF install described at VM-creation time and executed
/// later from the VM detail panel. Persisted as metadata/hvf-install.json so
/// an interrupted install can be retried after an app relaunch.
struct HvfWindowsInstallRequest: Codable, Equatable, Sendable {
    static let unfinished = "Windows isn’t installed on this VM yet. Open the VM in BridgeVM and finish the installation, then start it."
    var isoPath: String
    var diskGiB: Int

    static let fileName = "metadata/hvf-install.json"
    static let doneFileName = "metadata/hvf-install-done.json"

    static func load(bundlePath: String) -> HvfWindowsInstallRequest? {
        try? read(bundlePath: bundlePath)
    }
    static func read(bundlePath: String) throws -> HvfWindowsInstallRequest {
        let url = URL(fileURLWithPath: bundlePath).appendingPathComponent(fileName)
        return try JSONDecoder().decode(HvfWindowsInstallRequest.self, from: DurableFile.read(url))
    }
    @discardableResult
    func save(bundlePath: String) -> Bool {
        let url = URL(fileURLWithPath: bundlePath).appendingPathComponent(Self.fileName)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self), data.count <= VMLibrary.maximumConfigBytes else { return false }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Install plan (pure path/argument computation, unit-testable)

struct HvfWindowsInstallPlan: Equatable, Sendable {
    let repoRoot: URL
    let libraryRoot: URL
    let bundlePath: String
    let slug: String
    let request: HvfWindowsInstallRequest
    /// The setup files depend on the ISO (its size and date), the drivers' manifest, the answer file and BridgeVM's own parts.
    let sourceCacheKey: String

    init(repoRoot: URL, libraryRoot: URL = VMLibrary.root, bundlePath: String,
         slug: String, request: HvfWindowsInstallRequest) {
        self.repoRoot = repoRoot
        self.libraryRoot = libraryRoot
        self.bundlePath = bundlePath
        self.slug = slug
        self.request = request
        let files = HvfWindowsInstallFiles(bundlePath: bundlePath)
        let iso = try? FileManager.default.attributesOfItem(atPath: request.isoPath)
        sourceCacheKey = HvfWindowsInstallCacheIdentity.key(
            iso: "\(iso?[.size] ?? 0) \((iso?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)",
            inputs: [files.driverManifest, files.answerFile], repoRoot: repoRoot)
    }
    var sourceImagePath: String {
        libraryRoot.appendingPathComponent(
            "Derived/WindowsInstallSources/\(sourceCacheKey).raw").path
    }
    var wimlibPath: String? { HvfWindowsWimlib.resolve(repoRoot: repoRoot) }
    var catalogVerifierPath: String? {
        HvfWindowsCatalogVerifier.resolve(repoRoot: repoRoot)
    }
    var fileComparePath: String { repoRoot.appendingPathComponent("helpers/bv-file-compare.exe").path }

    var files: HvfWindowsInstallFiles { HvfWindowsInstallFiles(bundlePath: bundlePath) }
    var stagingDirectory: String { files.staging.path }
    var stagingTargetPath: String { files.stagedDisk.path }
    var stagingVarsPath: String { files.stagedVars.path }
    var stagingEvidenceDir: String { files.evidence.path }

    // MARK: commands

    /// Stage a: host-side WinPE scripted-installer source build from the ISO.
    func sourceBuildCommand() -> (environment: [String: String], arguments: [String]) {
        (
            environment: [
                "ISO": request.isoPath,
                "OUT": sourceImagePath,
                "WIMLIB": wimlibPath ?? "",
                "WINDOWS_GUEST_PAYLOAD_DIR": files.drivers.path,
                "WINDOWS_GUEST_PAYLOAD_MANIFEST": files.driverManifest.path,
                "WINDOWS_GUEST_PAYLOAD_CATALOG_VERIFIER": catalogVerifierPath ?? "",
                "WINDOWS_FILE_COMPARE": fileComparePath,
                "WINDOWS_UNATTEND_PATH": FileManager.default.fileExists(atPath: files.answerFile.path) ? files.answerFile.path : "",
            ],
            arguments: ["/bin/bash", "scripts/build-hvf-windows-scripted-source.sh"]
        )
    }

    /// The install VM's memory (the install script's default, given explicitly): the Mac's shared-memory
    /// notice counts it while that VM runs.
    static let installVMMemoryMiB = 4096

    /// Stage c: the unattended scripted install boot (WIM apply + bcdboot +
    /// unattended OOBE; reboots into the installed OS before exiting).
    func installCommand() -> [String] {
        let arguments = [
            "/bin/bash", "scripts/run-hvf-windows-scripted-install.sh",
            "--source", sourceImagePath,
            "--target", stagingTargetPath,
            "--vars", stagingVarsPath,
            "--evidence-dir", stagingEvidenceDir,
            "--release",
            "--skip-build",
            "--watchdog-ms", "1500000",
            "--ram-mib", String(Self.installVMMemoryMiB),
        ]
        return arguments
    }

    // MARK: validation

    private var isoRecoveryHint: String {
        let relativePath = WindowsHVFProductPolicy.installerISO
        let location = request.isoPath == bundlePath + "/" + relativePath ? "\(relativePath) in the VM’s folder" : "its original location"
        return "Create a new VM with the Windows 11 Arm ISO, or restore this VM’s ISO to \(location) and choose Try Again."
    }

    func validationError() -> String? {
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: request.isoPath) else {
            return "\(Self.isoUnreadable) \(isoRecoveryHint)"
        }
        if let missing = Self.installResourcePaths.first(where: {
            !fm.isReadableFile(atPath: repoRoot.appendingPathComponent($0).path)
        }) {
            NSLog("Windows installation resource missing: %@", missing)
            return WindowsFileFailureFeedback.reinstall
        }
        return wimlibPath == nil || catalogVerifierPath == nil ? WindowsFileFailureFeedback.reinstall : nil
    }
}

extension HvfWindowsInstallPlan {
    static let isoUnreadable = "BridgeVM can’t read this VM’s Windows ISO."

    /// The builder writes the digest last, so a file with one is complete.
    var sourceImageIsReady: Bool {
        [sourceImagePath, sourceImagePath + ".sha256"].allSatisfy(FileManager.default.fileExists)
    }
}
