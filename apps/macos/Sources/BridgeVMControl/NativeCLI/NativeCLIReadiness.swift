import Foundation

struct NativeCLIReadinessIssue: Codable, Equatable {
    let code: String
    let scope: String
    let summary: String

    init(_ issue: HvfWindowsReadinessIssue) {
        code = issue.code
        scope = issue.scope.rawValue
        summary = issue.summary
    }
}

struct NativeCLIReadiness: Encodable {
    let schema = "bridgevm.app-readiness.v1"
    let libraryPath: String
    let id: String
    let backendKind: String
    let runtimeState = "unobserved"
    let engineChecksPerformed: Bool
    let launchReady: Bool
    let launchBlockers: [NativeCLIReadinessIssue]
    let releaseBlockers: [NativeCLIReadinessIssue]
    let recoveryObservations: [String]
    var suspendStatePresent: Bool? = nil
}

extension NativeCLIReadiness {
    static func snapshot(rootURL: URL, id: String, repoRoot: URL = HvfEngineSession.defaultRepoRoot()) throws -> Self {
        let config = try NativeLibraryReader.readConfig(rootURL: rootURL, id: id)
        guard config.backendKind == "hvf-engine" else {
            return blocked(config: config, rootURL: rootURL, code: "unsupported-backend",
                           summary: BackendKind.unsupportedNotice)
        }
        guard config.installPending != true else {
            return blocked(config: config, rootURL: rootURL, code: "installation-pending",
                           summary: pendingInstallationSummary(for: config))
        }
        guard let engine = HvfEngineConfig.libraryVM(config, rootURL: rootURL) else {
            throw NativeCLIError.unavailable("BridgeVM couldn’t use this VM’s saved settings. Check the VM in BridgeVM.")
        }
        return Self(config: config, rootURL: rootURL,
                    report: engine.readiness(repoRoot: repoRoot), engineChecksPerformed: true)
    }

    static func pendingInstallationSummary(for config: VMConfig) -> String {
        // A disconnected drive looks the same as Windows not being installed yet.
        if let missing = LibraryModel.missingBundleRefusal(config) { return missing }
        guard HvfWindowsInstallFiles(bundlePath: config.bundlePath).isInterrupted else { return HvfWindowsInstallRequest.unfinished }
        guard HvfWindowsInstallRequest.load(bundlePath: config.bundlePath) != nil else {
            return LibraryModel.unreadableInstallRequest
        }
        return "Windows is installed. Select this VM in BridgeVM and choose \(HvfWindowsInstallStage.finishSaving) or Try Again to save the VM."
    }

    private static func blocked(config: VMConfig, rootURL: URL, code: String, summary: String) -> Self {
        let issue = HvfWindowsReadinessIssue(code: code, scope: .launch, summary: summary)
        let report = HvfWindowsReadinessReport(issues: [issue])
        return Self(config: config, rootURL: rootURL, report: report, engineChecksPerformed: false)
    }

    private init(config: VMConfig, rootURL: URL, report: HvfWindowsReadinessReport, engineChecksPerformed: Bool) {
        libraryPath = rootURL.path
        id = config.slug
        backendKind = config.backendKind
        self.engineChecksPerformed = engineChecksPerformed
        launchReady = engineChecksPerformed && report.launchReady
        launchBlockers = report.launchBlockers.map(NativeCLIReadinessIssue.init)
        releaseBlockers = report.releaseBlockers.map(NativeCLIReadinessIssue.init)
        recoveryObservations = NativeLibraryRecord(config: config, rootURL: rootURL).recoveryObservations
        if engineChecksPerformed { suspendStatePresent = Self.savedMemory(in: config) }
    }

    /// Missing media and unreadable entries are unknown, not a cold boot.
    static func savedMemory(in config: VMConfig) -> Bool? {
        guard config.bundlePath.hasPrefix("/") else { return nil }
        let state = HvfSuspend.stateURL(bundlePath: config.bundlePath)
        let metadata = state.deletingLastPathComponent()
        guard HvfWindowsSnapshotCommand.canonical(metadata), HvfWindowsSnapshotCommand.regularDirectory(metadata) else { return nil }
        var info = stat()
        guard lstat(state.path, &info) == 0 else { return errno == ENOENT ? false : nil }
        return info.st_mode & S_IFMT == S_IFREG ? true : nil
    }
}
