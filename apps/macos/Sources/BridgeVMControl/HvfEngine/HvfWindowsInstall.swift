import Foundation

// MARK: - Install request (persisted per VM bundle)

/// A pending Windows HVF install described at VM-creation time and executed
/// later from the VM detail panel. Persisted as metadata/hvf-install.json so
/// an interrupted install can be retried after an app relaunch.
struct HvfWindowsInstallRequest: Codable, Equatable, Sendable {
    static let unfinished = "Windows setup isn’t complete. Select this VM in BridgeVM and follow the setup instructions. If BridgeVM says setup drivers are missing, choose New VM to reuse the ISO."
    var isoPath: String
    var diskGiB: Int
    /// The image in the ISO to install (HvfWindowsEdition.index); nil is the first.
    var edition: Int?
    /// Absent in older requests and when installing the default image without a known name.
    var editionName: String?

    /// The requested image, not proof that Windows Setup has applied it.
    var editionLabel: String {
        Self.editionLabel(index: edition ?? 1, name: editionName)
    }

    static func editionLabel(index: Int, name: String?) -> String {
        "Image \(index)" + (name.map { ": " + $0 } ?? "")
    }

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
    init(repoRoot: URL, libraryRoot: URL = VMLibrary.root, bundlePath: String,
         slug: String, request: HvfWindowsInstallRequest) {
        self.repoRoot = repoRoot
        self.libraryRoot = libraryRoot
        self.bundlePath = bundlePath
        self.slug = slug
        self.request = request
    }
    var catalogVerifierPath: String? {
        HvfWindowsCatalogVerifier.resolve(repoRoot: repoRoot)
    }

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
                "OUT": files.setupDisk.path,
                "WINDOWS_GUEST_PAYLOAD_DIR": files.drivers.path,
                "WINDOWS_GUEST_PAYLOAD_MANIFEST": files.driverManifest.path,
                "WINDOWS_GUEST_PAYLOAD_CATALOG_VERIFIER": catalogVerifierPath ?? "",
                "WINDOWS_IMAGE_INDEX": String(request.edition ?? 1),
                "BRIDGEVM_EDITION_TOKEN": request.editionName.map(HvfWindowsEdition.nameToken) ?? "",
                "BRIDGEVM_EDITION_CHECKER": Bundle.main.executableURL?.path ?? "",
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
            "--source", files.setupDisk.path,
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

    static let invalidDiskSize = "This VM’s saved disk size is invalid. Create a new VM with the original Windows ISO."

    var targetDiskBytes: UInt64? {
        let gib = request.diskGiB
        guard gib > 0, gib <= Int64.max >> 30 else { return nil }
        return UInt64(gib) << 30
    }

    var missingISOMessage: String {
        let relativePath = WindowsHVFProductPolicy.installerISO
        return "\(Self.isoUnreadable) Create a new VM with the Windows 11 Arm ISO, or "
            + (request.isoPath == bundlePath + "/" + relativePath
                ? "put a copy of the ISO at \(relativePath) in the VM’s folder and choose Try Again. BridgeVM deletes that copy when installation finishes."
                : "restore this VM’s ISO to its original location and choose Try Again.")
    }

    static let missingBundle = "BridgeVM can’t find this VM’s folder. Reconnect its drive or put the whole folder back at this location:"

    static func missingBundleMessage(_ path: String) -> String? {
        guard path.hasPrefix("/"), (try? HvfUnavailableMediaDeletion.absent(path)) == true else { return nil }
        return missingBundle + "\n" + path
    }

    func validationError() -> String? {
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: request.isoPath) else {
            return Self.missingBundleMessage(bundlePath) ?? missingISOMessage
        }
        if let missing = Self.installResourcePaths.first(where: {
            !fm.isReadableFile(atPath: repoRoot.appendingPathComponent($0).path)
        }) {
            NSLog("Windows installation resource missing: %@", missing)
            return WindowsFileFailureFeedback.reinstall
        }
        return catalogVerifierPath == nil ? WindowsFileFailureFeedback.reinstall : nil
    }
}

extension HvfWindowsInstallPlan {
    static let isoUnreadable = "BridgeVM can’t read this VM’s Windows ISO."
}
