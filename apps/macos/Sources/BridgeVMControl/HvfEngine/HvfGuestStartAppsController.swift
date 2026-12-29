import Foundation
import BridgeVMRuntimeIO
import Combine

/// One VM window's Windows apps: the list the guest last gave, asked again when the menu bar opens and the list is
/// older than `staleAfter` (or on Refresh List), and the launches waiting for the guest's answer. run.log is read
/// only while something waits, from where it ended when the question went out.
@MainActor
final class HvfGuestStartAppsController: ObservableObject {
    enum Status: Equatable { case idle, loading, loaded, failed(String) }
    static let staleAfter: TimeInterval = 30
    static let recentLimit = 5
    @Published private(set) var apps: [HvfGuestStartApp] = []
    @Published private var recent: [HvfGuestStartApp] = []
    @Published private var pinned: Set<String> = []
    private let pinDefaults: UserDefaults
    private let pinsKey: String?
    @Published private(set) var status = Status.idle
    /// A launch the guest refused, in one sentence (the VM window shows it).
    var onNotice: (@MainActor (String) -> Void)?
    private weak var session: HvfEngineSession?
    private var pending: HvfGuestStartAppsRequest?
    private var launches: [HvfGuestStartAppLaunch] = []
    private var reader: TailOffsetReader?
    private var timer: Timer?
    private var loadedAt: Date?

    private var bootChange: AnyCancellable?

    init(session: HvfEngineSession, pinDefaults: UserDefaults = .standard) {
        self.session = session
        self.pinDefaults = pinDefaults
        pinsKey = session.config.libraryContext.map { HvfGuestStartApps.pinsKey(root: $0.rootURL, slug: $0.config.slug) }
        if let pinsKey { pinned = Set(pinDefaults.stringArray(forKey: pinsKey) ?? []) }
        if !pinned.isEmpty { session.pinnedAppsWaiting = self }
        // A reboot invalidates even a freshly loaded list and any answers still on their way.
        bootChange = session.$guestBoot.dropFirst().sink { [weak self] _ in
            guard let self else { return }
            pending = nil
            launches.removeAll()
            endReadingIfIdle()
            recent = []
            apps = []
            status = .idle
            if !pinned.isEmpty { self.session?.pinnedAppsWaiting = self }
        }
    }

    deinit { timer?.invalidate() }

    var unavailableReason: String? { HvfGuestStartApps.unavailableReason(session) }
    var menuApps: [HvfGuestStartApp] { HvfGuestStartApps.menuApps(apps, recent: recent, pinned: pinned) }
    var canPin: Bool { pinsKey != nil }
    func isPinned(_ app: HvfGuestStartApp) -> Bool { pinned.contains(app.appID.lowercased()) }

    /// Keep only the chosen IDs on this Mac. The name and the launch target always come from this boot's list.
    func togglePin(_ app: HvfGuestStartApp) {
        guard let pinsKey, apps.contains(app) else { return }
        let id = app.appID.lowercased()
        if isPinned(app) { pinned.remove(id) } else { pinned.insert(id) }
        if pinned.isEmpty { pinDefaults.removeObject(forKey: pinsKey) }
        else { pinDefaults.set(Array(pinned), forKey: pinsKey) }
    }

    /// Match the list's case-insensitive AppIDs, using the current name and launch spelling after a refresh.
    private func currentApp(_ app: HvfGuestStartApp) -> HvfGuestStartApp? {
        let id = app.appID.lowercased()
        return apps.first { $0.appID.lowercased() == id }
    }

    /// What the menu says while it lists no app.
    var statusText: String {
        switch status {
        case .idle: return HvfGuestStartApps.notLoaded
        case .loading: return HvfGuestStartApps.loading
        case .loaded: return HvfGuestStartApps.empty
        case let .failed(message): return message
        }
    }

    /// Asks again unless a question is under way or the list is younger than `staleAfter`.
    func loadIfStale(now: Date = Date()) {
        if status == .loaded, let loadedAt, now.timeIntervalSince(loadedAt) < Self.staleAfter { return }
        refresh()
    }

    @discardableResult
    func refresh() -> Bool {
        guard pending == nil, let session, HvfGuestStartApps.unavailableReason(session) == nil else { return false }
        let request = HvfGuestStartAppsRequest(now: session.guestNow())
        beginReading(session)
        guard session.sendCtl(request.command) else {
            status = .failed(HvfGuestStartApps.notSent)
            endReadingIfIdle()
            return false
        }
        pending = request
        status = .loading
        return true
    }

    /// True only means the request went out. Wait for the guest's reply before promoting the app.
    func launch(_ app: HvfGuestStartApp) -> Bool {
        guard let session, HvfGuestStartApps.unavailableReason(session) == nil,
              let launch = HvfGuestStartAppLaunch(app: app, now: session.guestNow()) else { return false }
        return send(launch, to: session)
    }

    func openSharedFolder() -> Bool {
        guard let session, session.canOpenWindowsShare else { return false }
        return send(.init(sharedFolderAt: session.guestNow()), to: session)
    }

    private func send(_ launch: HvfGuestStartAppLaunch, to session: HvfEngineSession) -> Bool {
        beginReading(session)
        guard session.sendCtl(launch.command) else { endReadingIfIdle(); return false }
        launches.append(launch)
        return true
    }

    func poll() {
        guard let session, let reader else { return }
        let lines = reader.readNewLines(from: session.config.runLogURL)
        let now = session.guestNow()
        var updated = recent
        if let result = pending?.consume(lines: lines, now: now) {
            pending = nil
            switch result {
            case let .success(list):
                apps = list
                updated = recent.compactMap { currentApp($0) }
                loadedAt = Date()
                status = .loaded
            case .failure(.unavailable): status = .failed(HvfGuestStartApps.listUnavailable)
            case .failure(.expired): status = .failed(HvfGuestStartApps.noAnswer)
            case .failure(.restarted): status = .idle // asked again when the menu opens
            }
        }
        var refusals: [String] = []
        launches.removeAll { launch in
            guard let answer = launch.consume(lines: lines, now: now) else { return false }
            guard let launched = launch.app else {
                if answer == .refused { refusals.append(HvfGuestStartApps.shareFailed) }
                return true
            }
            if answer == .refused { refusals.append(HvfGuestStartApps.launchFailed(launched.name)) }
            if answer == .opened, let app = currentApp(launched) {
                updated.removeAll { $0 == app }
                updated.insert(app, at: 0)
                if updated.count > Self.recentLimit { updated.removeLast() }
            }
            return true
        }
        if updated != recent { recent = updated }
        endReadingIfIdle()
        // A modal notice can run a nested event loop and synchronously invalidate this list.
        let boot = session.guestBoot
        for message in refusals {
            guard session.guestBoot == boot else { break }
            onNotice?(message)
        }
    }

    private func beginReading(_ session: HvfEngineSession) {
        guard reader == nil else { return }
        reader = TailOffsetReader(startingAt: TailOffsetReader.size(of: session.config.runLogURL) ?? 0)
        // The common modes include the menu's event tracking: the list fills in while the menu that asked is open.
        // A main run-loop timer fires on the main thread, so it reads at once (a Task would wait for the menu).
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func endReadingIfIdle() {
        guard pending == nil, launches.isEmpty else { return }
        timer?.invalidate()
        timer = nil
        reader = nil
    }
}
