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
        if let session = entries[slug]?.session, session.stage != .idle { return session }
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
            if case .failed(let message) = entry.session.stage,
               message.hasPrefix(HvfWindowsInstallPlan.missingBundle) || message == LibraryModel.unreadableInstallRequest {
                return HvfWindowsInstallRequest.load(bundlePath: entry.sourceConfig.bundlePath) == nil
            }
            return true
        }
    }
}
