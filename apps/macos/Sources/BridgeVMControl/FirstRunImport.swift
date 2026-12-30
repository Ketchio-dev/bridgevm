import Foundation

/// New VM's disk import: an installed Windows or Linux disk, or an empty one for a Linux installer ISO, becomes a VM
/// in the library. The files are the user's own choices, so they are all checked here, before any copy.
enum FirstRunImport {
    /// Only the disk is required; without a vTPM state folder the VM gets a fresh TPM.
    struct Inputs: Equatable, Sendable {
        var displayName: String
        var diskPath: String
        var varsPath: String = ""
        var vtpmStateDir: String?; var vtpmRecoveryPackagePath: String? = nil
        var vtpmRecoveryCodePath: String? = nil
        var memMiB: Int
        var cpuCount: Int
        var linux = false
        /// The form showed either a disk to copy or an installer for a new disk.
        var expectsInstaller: Bool?
        /// The new disk's size, when `diskPath` is a Linux installer ISO.
        var diskGiB = 64
        /// Where the VM's files go; nil is the library.
        var storageDir: URL?
        var networkEnabled = true
        var shareClipboard = true
        var shareFolder = true
        var shareToWindowsOnly = false
    }

    enum ValidationError: LocalizedError, Equatable, CustomStringConvertible {
        case emptyName, invalidName
        /// The Create sheet's sentence for the disk and UEFI variables files.
        case media(String)
        case unsupportedDiskFormat(String)
        case vtpmNotADirectory(String), vtpmRecoveryMissing(String), vtpmRecoveryWithoutState
        case vtpmRecoveryPackageRequired, vtpmRecoveryCodeRequired, vtpmRecoveryCodeShared(String)
        case badResources(memMiB: Int, cpuCount: Int)

        var errorDescription: String? { description }

        var description: String {
            switch self {
            case .emptyName: return "Enter a name for the VM."
            case .invalidName: return VMLibrary.vmNameRule
            case .media(let sentence): return sentence
            case .unsupportedDiskFormat(let format):
                return "To import a \(format) disk, convert it to RAW, QCOW2, VDI, VHD, or VHDX, for example with qemu-img convert -O qcow2 in Terminal, then choose the converted file."
            case .vtpmNotADirectory(let p): return "Choose the folder that holds the original TPM data. There’s no folder at \(p)."
            case .vtpmRecoveryMissing(let p): return "BridgeVM can’t use the recovery file at \(p). Choose the original file again."
            case .vtpmRecoveryPackageRequired: return "Choose the TPM recovery package."
            case .vtpmRecoveryCodeRequired: return "Choose the TPM recovery code file."
            case .vtpmRecoveryCodeShared(let p):
                return "Other accounts on this Mac can open the recovery code file at \(p). In Finder, choose File > Get Info and set everyone except you to No Access under Sharing & Permissions, then import again."
            case .vtpmRecoveryWithoutState: return "Choose the TPM data folder to use these recovery files."
            case .badResources(let mem, let cpu):
                return "Choose at least 2 GB of memory and 1 to 64 CPUs. The current settings are \(VMResourceLimits.memoryText(mib: mem)) and \(VMResourceLimits.cpuText(cpu))."
            }
        }
    }

    static let mediaChanged = "The Linux disk or installer changed. In New VM, choose the file again and check the boot settings."

    /// Validate user inputs with the Create sheet's name and file checks, plus the
    /// first-run resource and vTPM checks.
    static func validate(
        _ inputs: Inputs,
        fileManager: FileManager = .default
    ) -> ValidationError? {
        if inputs.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .emptyName
        }
        if VMLibrary.normalizedVMName(inputs.displayName) == nil { return .invalidName }
        if inputs.memMiB < 2048 || !HvfEngineConfig.supportedCPURange.contains(inputs.cpuCount) {
            return .badResources(memMiB: inputs.memMiB, cpuCount: inputs.cpuCount)
        }
        let problem = VMLibrary.windowsHVFImportError(targetDiskPath: inputs.diskPath, varsPath: inputs.varsPath)
        let installer = inputs.linux && problem == VMLibrary.installerISORefusal
        if let problem, !installer { return .media(HvfLinuxGuest.text(problem, linux: inputs.linux)) }
        if let expected = inputs.expectsInstaller, expected != installer { return .media(mediaChanged) }
        if let error = FirstRunImportVTPMValidation.validate(inputs, fileManager: fileManager) { return error }
        return nil
    }

    /// Bundle layout the HVF backend expects (see HvfEngineConfig).
    struct BundleLayout {
        let bundleURL: URL
        var diskURL: URL { bundleURL.appendingPathComponent("disks/hvf-target.raw") }
        var varsURL: URL { bundleURL.appendingPathComponent("metadata/hvf-vars.fd") }
        var vtpmURL: URL { bundleURL.appendingPathComponent("metadata/vtpm", isDirectory: true) }
    }

    /// Materialize the bundle for `slug` under `libraryRoot` and place the
    /// selected inputs into it. Disk and vars are independent copies so guest
    /// writes cannot modify the source or another imported VM; a container
    /// disk becomes a RAW copy.
    /// Returns the configuration for the caller to persist.
    static func register(
        _ inputs: Inputs,
        slug: String,
        libraryRoot: URL,
        fileManager: FileManager = .default, snapshotHelper: URL = HvfMediaImportHelper.bundled
    ) throws -> VMConfig {
        let prepared = try prepare(inputs, slug: slug, libraryRoot: libraryRoot,
            fileManager: fileManager, snapshotHelper: snapshotHelper)
        VMLibrary.windowsShareRegistrationLock.withLock { prepared.assignNewShare(in: libraryRoot, inputs: inputs) }
        prepared.preserve()
        return prepared.config
    }
}

/// Owns the reserved entry until publication or a conflict requires preservation.
/// This object stays on the import worker; only the value configuration crosses actors.
final class FirstRunImportPreparation {
    private(set) var config: VMConfig
    private let destination: FirstRunImportDestination
    private let importedVTPMKey: ImportedVTPMKeyCustody?
    private var preserved = false

    init(config: VMConfig, destination: FirstRunImportDestination, importedVTPMKey: ImportedVTPMKeyCustody?) {
        self.config = config
        self.destination = destination
        self.importedVTPMKey = importedVTPMKey
    }

    func assignNewShare(in libraryRoot: URL, inputs: FirstRunImport.Inputs) {
        guard inputs.shareFolder, !config.isLinux else { return }
        config.enableNewWindowsShare(otherRegistrations: VMLibrary.scan(rootURL: libraryRoot).configs,
                                     toWindowsOnly: inputs.shareToWindowsOnly)
    }

    func preserve() { preserved = true; importedVTPMKey?.preserve() }
    deinit {
        if !preserved, !destination.removeIfOwned() { importedVTPMKey?.preserve() }
    }
}

extension FirstRunImport {
    static func prepare(
        _ inputs: Inputs, slug: String, libraryRoot: URL,
        fileManager: FileManager = .default, snapshotHelper: URL = HvfMediaImportHelper.bundled,
        converting: @escaping (HvfImportedDiskFormat, Int) -> Void = { _, _ in }
    ) throws -> FirstRunImportPreparation {
        let destination = try FirstRunImportDestination(
            slug: slug, libraryRoot: libraryRoot, storageDir: inputs.storageDir, fileManager: fileManager)
        var completed = false
        defer { if !completed { destination.removeIfOwned() } }
        let bundleURL = destination.root.appendingPathComponent("bundle", isDirectory: true)
        let layout = BundleLayout(bundleURL: bundleURL)
        try fileManager.createDirectory(
            at: layout.diskURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(
            at: layout.varsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: layout.vtpmURL, withIntermediateDirectories: true)

        let installs = inputs.linux && VMLibrary.isInstallerISO(inputs.diskPath)
        if let expected = inputs.expectsInstaller, expected != installs { throw ValidationError.media(mediaChanged) }
        if installs {
            if let problem = HvfImportSpace.blankDiskRefusal(gib: inputs.diskGiB, into: layout.diskURL.deletingLastPathComponent()) {
                throw ValidationError.media(problem)
            }
            try HvfLinuxGuest.writeEmptyDisk(to: layout.diskURL, gib: inputs.diskGiB)
            try HvfLinuxGuest.writeEmptyVars(to: layout.varsURL)
        } else {
            try HvfMediaImport.copy(disk: inputs.diskPath, vars: inputs.varsPath,
                toDisk: layout.diskURL, toVars: layout.varsURL, helper: snapshotHelper, fileManager: fileManager,
                linux: inputs.linux, converting: converting)
        }
        let keyCustody = try FirstRunImportVTPMRecovery.materialize(inputs, destinationStableVMID: destination.slug,
            destination: layout.vtpmURL, fileManager: fileManager)

        var config = VMConfig(
            id: destination.slug,
            name: inputs.displayName,
            displayName: inputs.displayName,
            backendKind: BackendKind.hvfEngine.rawValue,
            bundlePath: bundleURL.path,
            runnerPath: "",
            launchSpecPath: "",
            handoffPath: "",
            sshKeyPath: "",
            sshUser: "bridge",
            leasesPath: "",
            guestName: inputs.displayName,
            displayWidth: 1280,
            displayHeight: 720
        )
        if inputs.linux { config.bootMode = HvfLinuxGuest.bootMode }
        config.setSharesClipboard(inputs.shareClipboard)
        if installs { config.isoPath = URL(fileURLWithPath: inputs.diskPath).standardizedFileURL.path }
        config.diskPath = layout.diskURL.path
        config.memMiB = inputs.memMiB
        config.cpuCount = inputs.cpuCount
        config.networkEnabled = inputs.networkEnabled
        completed = true
        return FirstRunImportPreparation(config: config, destination: destination, importedVTPMKey: keyCustody)
    }
}

enum FirstRunImportWorker {
    /// Runs entirely on the worker. Published or conflicting registrations
    /// preserve prepared files; undisputed prepublication failures roll back.
    static func run(
        _ inputs: FirstRunImport.Inputs, libraryRoot: URL,
        snapshotHelper: URL = HvfMediaImportHelper.bundled,
        progress: @escaping @Sendable (FirstRunImportStage) -> Void = { _ in },
        publish: (VMConfig, URL) -> VMRegistrationCommitOutcome = { VMLibrary.createOutcome($0, rootURL: $1) }
    ) -> FirstRunImportResult {
        progress(.validating)
        if let error = FirstRunImport.validate(inputs) { return .failed(error.description) }
        do {
            try FirstRunImportVTPMRecovery.check(inputs)
        } catch {
            // These sentences name the problem; the import sentence below is about disks and space.
            NSLog("%@", WindowsFileFailureFeedback.diagnostic("import-vtpm-check", error))
            return .failed(error.localizedDescription)
        }
        // A Linux installer stays in place. Only a disk copy or conversion can be cancelled.
        let installing = inputs.expectsInstaller ?? (inputs.linux && VMLibrary.isInstallerISO(inputs.diskPath))
        do {
            if !installing {
                // A fixed VHD is copied and checked before conversion.
                if let format = HvfImportedDiskFormat.detect(path: inputs.diskPath), format != .vhd {
                    progress(.converting(format, percent: 0))
                } else {
                    progress(.copying)
                }
            }
            let prepared = try HvfHelperProcess.$diskCopy.withValue({ progress(.copyingDisk(percent: $0)) }) {
                try HvfHelperProcess.$diskCheck.withValue({ progress(.checkingDisk(percent: $0)) }) {
                    try FirstRunImport.prepare(inputs, slug: VMLibrary.registrationSlug(for: inputs.displayName),
                        libraryRoot: libraryRoot, snapshotHelper: snapshotHelper,
                        converting: { progress(.converting($0, percent: $1)) })
                }
            }
            progress(.saving)
            return VMLibrary.windowsShareRegistrationLock.withLock {
                prepared.assignNewShare(in: libraryRoot, inputs: inputs)
                return finishPublication(publish(prepared.config, libraryRoot), prepared: prepared)
            }
        } catch let error as FirstRunImport.ValidationError {
            return .failed(error.description)
        } catch is HvfHelperProcess.Cancelled {
            return .cancelled
        } catch is FirstRunImportDestination.NameInUse {
            return .failed(FirstRunImportDestination.NameInUse.sentence)
        } catch {
            if installing {
                return .failed(WindowsFileFailureFeedback.report("linux-install", error, sentence:
                    "BridgeVM couldn’t create the Linux VM files. Check that you can save files on the drive and have enough free space, or choose another Location in Advanced settings."))
            }
            let message = WindowsFileFailureFeedback.reportImport("import", error)
            // The native pair copy reports a missing source without saying which file disappeared.
            let failure = error as NSError
            let missing = failure.domain == "BridgeVM.MediaImport"
                ? failure.localizedDescription.hasSuffix("(os error 2)")
                : (error as? CocoaError)?.code == .fileReadNoSuchFile
            if missing, message == WindowsFileFailureFeedback.importing, !inputs.varsPath.isEmpty,
               (try? HvfUnavailableMediaDeletion.absent(inputs.varsPath)) == true,
               FileManager.default.isReadableFile(atPath: inputs.diskPath) {
                return .failed("BridgeVM can’t find the UEFI variables file. Reconnect its drive or choose the matching file again, then retry the import.")
            }
            return .failed(message)
        }
    }
}

extension FirstRunImportWorker {
    static func finishPublication(_ outcome: VMRegistrationCommitOutcome,
        prepared: FirstRunImportPreparation) -> FirstRunImportResult {
        if outcome.preservesPreparedDestination { prepared.preserve() }
        switch outcome {
        case .committed:
            return .committed(prepared.config)
        case .notPublished(let error):
            let message = error is VMRegistrationCollision
                ? "Another VM took this ID. BridgeVM kept the files it prepared but didn’t add this VM. Choose Change and Try Again… and enter a different name."
                : WindowsFileFailureFeedback.publication
            return .failed(WindowsFileFailureFeedback.report("import-publication", error, sentence: message))
        case .publishedButUnsynced(let error):
            return .publishedButUnsynced(prepared.config,
                WindowsFileFailureFeedback.report("import-publication-sync", error, sentence: WindowsFileFailureFeedback.unsynced))
        }
    }
}
