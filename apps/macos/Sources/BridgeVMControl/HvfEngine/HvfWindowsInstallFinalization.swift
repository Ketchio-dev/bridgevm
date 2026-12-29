import Darwin
import Foundation

/// Where one VM's install keeps its media and results.
struct HvfWindowsInstallFiles {
    let bundle: URL
    init(bundlePath: String) { bundle = URL(fileURLWithPath: bundlePath) }

    var metadata: URL { bundle.appendingPathComponent("metadata", isDirectory: true) }
    var staging: URL { metadata.appendingPathComponent(HvfWindowsInstallStaging.directoryName, isDirectory: true) }
    /// Windows PE with the installer, built from the ISO for this attempt.
    var setupDisk: URL { staging.appendingPathComponent("setup.raw") }
    var stagedDisk: URL { staging.appendingPathComponent("target.raw") }
    var stagedVars: URL { staging.appendingPathComponent("vars.fd") }
    var evidence: URL { staging.appendingPathComponent(HvfWindowsInstallStaging.evidenceName, isDirectory: true) }
    /// Written once Windows Setup succeeded and the staged pair is on the drive.
    var installed: URL { staging.appendingPathComponent("installed") }
    var iso: URL { bundle.appendingPathComponent(WindowsHVFProductPolicy.installerISO) }
    var disk: URL { bundle.appendingPathComponent("disks/hvf-target.raw") }
    var vars: URL { metadata.appendingPathComponent("hvf-vars.fd") }
    var receipt: URL { metadata.appendingPathComponent("secure-boot-provisioning.json") }
    var control: URL { metadata.appendingPathComponent("hvf.ctl") }
    var pendingRequest: URL { bundle.appendingPathComponent(HvfWindowsInstallRequest.fileName) }
    var doneRequest: URL { bundle.appendingPathComponent(HvfWindowsInstallRequest.doneFileName) }
    var drivers: URL { metadata.appendingPathComponent("windows-guest-payload", isDirectory: true) }
    var driverManifest: URL { metadata.appendingPathComponent("windows-guest-payload.tsv") }
    var answerFile: URL { metadata.appendingPathComponent("windows-install-unattend.xml") }
    var log: URL { bundle.appendingPathComponent("logs/install-run.log") }
    /// An earlier build’s journaled copies. A finished VM drops them; a pending one installs again.
    var earlierTransaction: URL { metadata.appendingPathComponent("hvf-install-finalization", isDirectory: true) }

    /// Windows is installed but not saved yet: finish the save instead of installing again.
    var isInterrupted: Bool { FileManager.default.fileExists(atPath: installed.path) }
}

/// Saves an installed Windows. The staged pair reaches the drive before `installed` exists, the
/// UEFI vars and disk are renamed into place, and vm.json is published last. Every step can run
/// again after a crash, so a library scan or Try Again completes what `installed` promises.
enum HvfWindowsInstallFinalization {
    typealias SecureBootSeeder = (_ varsPath: String, _ diskPath: String) throws -> Data

    static func finalize(plan: HvfWindowsInstallPlan, secureBootSeeder: SecureBootSeeder = defaultSecureBootSeeder,
                         checkpoint: () throws -> Void = {}) throws {
        let files = HvfWindowsInstallFiles(bundlePath: plan.bundlePath)
        try locked(files) {
            if !files.isInterrupted {
                try DurableFile.sync(files.stagedDisk)
                try DurableFile.sync(files.stagedVars)
                try DurableFile.write(Data(), to: files.installed)
            }
            try checkpoint()
            _ = try commit(files, slug: plan.slug, libraryRoot: plan.libraryRoot,
                           secureBootSeeder: secureBootSeeder, checkpoint: checkpoint)
        }
    }

    struct PublishedButUnconfirmed: Error {
        let config: VMConfig
        let cause: Error
        static let message = "Windows is installed, but BridgeVM couldn’t confirm the save. Keep the drive connected and check the VM in the library before starting it."
    }

    /// Runs in every library scan: finishes an interrupted save, or removes what a finished one left.
    static func reconcile(config: VMConfig, libraryRoot: URL, secureBootSeeder: SecureBootSeeder = defaultSecureBootSeeder)
        -> (config: VMConfig, issue: String?) {
        let files = HvfWindowsInstallFiles(bundlePath: config.bundlePath)
        guard config.installPending == true else {
            if [files.staging, files.earlierTransaction].contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                // A previous save may have published vm.json without syncing its directory.
                // Confirm it before throwing away the files a pending registration needs.
                if files.isInterrupted {
                    do { try DurableFile.sync(libraryRoot.appendingPathComponent(config.slug)) }
                    catch { return (config, PublishedButUnconfirmed.message) }
                }
                cleanUp(files)
            }
            return (config, nil)
        }
        guard files.isInterrupted else { return (config, nil) }
        do {
            let committed = try locked(files) {
                try commit(files, slug: config.slug, libraryRoot: libraryRoot, secureBootSeeder: secureBootSeeder)
            }
            return (committed, nil)
        } catch let published as PublishedButUnconfirmed {
            return (published.config, PublishedButUnconfirmed.message)
        } catch is Busy {
            return (config, nil)
        } catch {
            return (config, "Windows can’t start until setup recovers the interrupted installation. \(error.localizedDescription)")
        }
    }

    private static func commit(_ files: HvfWindowsInstallFiles, slug: String, libraryRoot: URL,
                               secureBootSeeder: SecureBootSeeder, checkpoint: () throws -> Void = {}) throws -> VMConfig {
        let fm = FileManager.default
        if fm.fileExists(atPath: files.stagedDisk.path) {
            // Seed a copy: a crash while seeding must leave the installer's vars as they were.
            let seeded = files.staging.appendingPathComponent("vars-seeded.fd")
            try? fm.removeItem(at: seeded)
            try fm.copyItem(at: files.stagedVars, to: seeded)
            let receipt = try secureBootSeeder(seeded.path, files.stagedDisk.path)
            try DurableFile.sync(seeded)
            try DurableFile.write(receipt, to: files.receipt)
            try DurableFile.rename(seeded, to: files.vars)
            try checkpoint()
            try fm.createDirectory(at: files.disk.deletingLastPathComponent(), withIntermediateDirectories: true)
            try DurableFile.rename(files.stagedDisk, to: files.disk)
            try checkpoint()
        }
        guard fm.fileExists(atPath: files.disk.path) else { throw CocoaError(.fileNoSuchFile) }
        try DurableFile.write(DurableFile.read(files.pendingRequest), to: files.doneRequest)
        if !fm.fileExists(atPath: files.control.path) { try DurableFile.write(Data(), to: files.control) }
        try? fm.createDirectory(at: files.log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? DurableFile.rename(files.evidence.appendingPathComponent("run.log"), to: files.log)
        let saved = libraryRoot.appendingPathComponent(slug).appendingPathComponent("vm.json")
        var config = try JSONDecoder().decode(VMConfig.self, from: DurableFile.read(saved))
        // A slug can be reused during Setup. Only publish against the same bundle, keeping its latest settings.
        guard let bundle = NativeRuntimeFileIdentity(directoryAt: files.bundle.path),
              NativeRuntimeFileIdentity(directoryAt: config.bundlePath) == bundle else {
            throw HvfWindowsInstallStaging.Failure("The library entry changed during setup. Restore the original VM entry and try again.")
        }
        config.id = slug
        config.installPending = false
        let registration = try config.vmJSON(keepingUnknownKeysOf: saved)
        do {
            try DurableFile.write(registration, to: saved)
            try checkpoint()
        } catch {
            // rename can succeed before the directory sync fails. Only recognize
            // the exact registration we prepared, not another VM using this slug.
            guard (try? DurableFile.read(saved)) == registration else { throw error }
            throw PublishedButUnconfirmed(config: config, cause: error)
        }
        cleanUp(files)
        return config
    }

    /// `staging` goes last: while it exists a later scan comes back for the rest.
    private static func cleanUp(_ files: HvfWindowsInstallFiles) {
        for url in [files.pendingRequest, files.iso, files.earlierTransaction, files.staging] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private struct Busy: LocalizedError {
        var errorDescription: String? { "Another task is finishing this Windows installation." }
    }

    /// A library scan, in this process or the CLI, must not commit beside the installer.
    private static func locked<T>(_ files: HvfWindowsInstallFiles, _ body: () throws -> T) throws -> T {
        let descriptor = open(files.staging.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw DurableFile.posixError() }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Busy() }
        return try body()
    }

    static func defaultSecureBootSeeder(_ varsPath: String, _ diskPath: String) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(HvfWindowsBootSeed.seedFile(varsPath: varsPath, diskPath: diskPath))
    }
}
