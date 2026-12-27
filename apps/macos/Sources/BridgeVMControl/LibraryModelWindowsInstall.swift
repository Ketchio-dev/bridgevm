import Foundation

/// A library owns install work independently of the selected detail view.
@MainActor
final class HvfWindowsInstallSessionStore {
    typealias Factory = @MainActor (HvfWindowsInstallPlan) -> HvfWindowsInstallSession
    private var entries: [String: HvfWindowsInstallSessionRecord] = [:]
    private let makeSession: Factory
    /// The install that finished each VM, whose record is gone once the VM is no longer pending.
    private var finished: [String: HvfWindowsInstallSession] = [:]

    init(makeSession: @escaping Factory) { self.makeSession = makeSession }

    var sessions: [HvfWindowsInstallSession] { entries.values.map(\.session) }

    func record(for slug: String) -> HvfWindowsInstallSessionRecord? { entries[slug] }

    func finish(_ session: HvfWindowsInstallSession, slug: String) { finished[slug] = session }

    /// The install the CLI reports: the one that runs or ended in this app, or the one that finished this VM.
    func sessionToFollow(slug: String, _ config: VMConfig?) -> HvfWindowsInstallSession? {
        if let entry = entries[slug], entry.session.stage != .idle {
            // An active attempt remains observable and cancellable even if its registration changes.
            // Once it ends, don't give its log or retry advice to a different pending installation.
            let session = entry.session
            if session.isRunning { return session }
            guard let config, entry.sourceConfig == config else { return nil }
            if session.needsInstallFiles {
                // Keep the reason available until the user reconnects the drive or restores the request.
                return HvfWindowsInstallRequest.load(bundlePath: config.bundlePath) == nil ? session : nil
            }
            guard session.belongsToBundle(at: config.bundlePath),
                  HvfWindowsInstallRequest.load(bundlePath: config.bundlePath) == entry.request else { return nil }
            return session
        }
        // An unchanged vm.json does not prove the bundle at that path is still the same directory.
        guard let session = finished[slug], let config, config.installPending == false,
              session.admittedBundle == NativeRuntimeFileIdentity(directoryAt: config.bundlePath) else { return nil }
        return session
    }

    func isActive(slug: String) -> Bool { entries[slug]?.session.isRunning == true }

    func session(for config: VMConfig, libraryRoot: URL, repoRoot: URL) -> HvfWindowsInstallSession {
        // The accepted plan stays authoritative until its work ends, even when
        // registration or request metadata changes while another view is open.
        if let entry = entries[config.slug], entry.session.isRunning { return entry.session }
        let request = HvfWindowsInstallRequest.load(bundlePath: config.bundlePath)
            ?? HvfWindowsInstallRequest(isoPath: "", diskGiB: 64)
        if let entry = entries[config.slug], entry.sourceConfig == config,
           entry.request == request { return entry.session }
        let session = makeSession(HvfWindowsInstallPlan(repoRoot: repoRoot, libraryRoot: libraryRoot,
            bundlePath: config.bundlePath, slug: config.slug, request: request))
        entries[config.slug] = HvfWindowsInstallSessionRecord(sourceConfig: config, request: request, session: session)
        return session
    }

    func owns(_ session: HvfWindowsInstallSession, for config: VMConfig) -> Bool {
        guard let entry = entries[config.slug] else { return false }
        return entry.session === session && entry.sourceConfig == config
    }

    /// Status and cancel follow retained work, but a new install request targets the VM on disk.
    func matchesActiveInstall(_ session: HvfWindowsInstallSession, for config: VMConfig) -> Bool {
        owns(session, for: config) && session.belongsToBundle(at: config.bundlePath)
            && HvfWindowsInstallRequest.load(bundlePath: config.bundlePath) == session.plan.request
    }

    func retainedControls(excludingSlugs: Set<String>) -> [LibraryRetainedControlDescriptor] {
        entries.values.compactMap { $0.retainedControl(excludingSlugs: excludingSlugs) }
    }

    func reconcile(with configs: [VMConfig]) {
        let pendingSlugs = Set(configs.filter {
            $0.engineKind == .hvfEngine && $0.installPending == true
        }.map(\.slug))
        entries = entries.filter { slug, entry in
            if entry.session.isRunning { return true }
            guard pendingSlugs.contains(slug) else { return false }
            // Check Again: an installation refused before validation can start fresh once its files return.
            if entry.session.needsInstallFiles {
                return HvfWindowsInstallRequest.load(bundlePath: entry.sourceConfig.bundlePath) == nil
            }
            // Don't carry a finished attempt's error or logs into a reloaded replacement VM.
            return entry.session.stage == .idle || entry.session.belongsToBundle(at: entry.sourceConfig.bundlePath)
        }
    }
}

private extension HvfWindowsInstallSession {
    /// A replacement directory can contain the exact same installer request as the last attempt.
    func belongsToBundle(at path: String) -> Bool {
        guard let admittedBundle else { return false }
        return admittedBundle == NativeRuntimeFileIdentity(directoryAt: path)
    }

    var needsInstallFiles: Bool {
        guard case .failed(let message) = stage else { return false }
        return message.hasPrefix(HvfWindowsInstallPlan.missingBundle) || message == LibraryModel.unreadableInstallRequest
    }
}
