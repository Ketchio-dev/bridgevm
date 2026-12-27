import Darwin
import Foundation

/// Scripted-install media live in `<bundle>/metadata/hvf-install-staging`: a 0700
/// directory this user creates for each fresh attempt. Fixed names in a shared
/// temporary directory could be pre-created, linked or read by other local users.
enum HvfWindowsInstallStaging {
    static let directoryName = "hvf-install-staging"
    static let evidenceName = "evidence"

    static func prepare(_ plan: HvfWindowsInstallPlan) throws {
        // Saved GiB must fit the signed file offset before anything from the last attempt is removed.
        guard let bytes = plan.targetDiskBytes else { throw Failure(HvfWindowsInstallPlan.invalidDiskSize) }
        let fm = FileManager.default
        let files = HvfWindowsInstallFiles(bundlePath: plan.bundlePath)
        // Nobody else may write here, or they could swap staging out from under the runner.
        for directory in [files.bundle, files.metadata] {
            guard owned(directory, privately: true) else {
                throw Failure("The installation folder must be owned by the current user and writable only by that user: \(directory.path)")
            }
        }
        if (try? fm.attributesOfItem(atPath: files.staging.path)) != nil {
            guard owned(files.staging) else { throw Failure("Rejected an unexpected entry at \(files.staging.path)") }
            try fm.removeItem(at: files.staging)
        }
        try? fm.removeItem(at: files.earlierTransaction)
        for directory in [files.staging, files.evidence] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let seed = try HvfWindowsBootSeed.bundledSeed()
        for (url, contents) in [(files.stagedVars, seed), (files.stagedDisk, Data())] {
            guard fm.createFile(atPath: url.path, contents: contents, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let target = try FileHandle(forWritingTo: files.stagedDisk)
        try target.truncate(atOffset: bytes)
        try target.close()
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = files.staging
        try? url.setResourceValues(values)
    }

    /// Cancelled or failed fresh attempts drop the large media; the evidence stays for diagnosis.
    static func discardMedia(_ plan: HvfWindowsInstallPlan, admittedBundle: NativeRuntimeFileIdentity?) {
        let files = plan.files
        // The user may have moved the VM and put another bundle at this path while Setup ran.
        guard let admittedBundle, NativeRuntimeFileIdentity(directoryAt: plan.bundlePath) == admittedBundle,
              owned(files.staging), !files.isInterrupted else { return }
        for url in [files.setupDisk, files.stagedDisk, files.stagedVars] { try? FileManager.default.removeItem(at: url) }
    }

    /// A real directory of this user, not a link to one.
    private static func owned(_ url: URL, privately: Bool = false) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid()
            && (!privately || info.st_mode & 0o022 == 0)
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
