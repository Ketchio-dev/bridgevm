import Foundation
import BridgeVMRuntimeIO
import Combine
import BridgeVMWindowProtocol

extension GuestWindowRecord {
    var windowTarget: String { "\(id):\(processID)" }
    var canBringToFront: Bool {
        !isTaskbar && !isPopup && (!isForeground || isMinimized) && Int64(id) != nil
    }
}

@MainActor
final class HvfWindowInventoryController: ObservableObject {
    @Published private(set) var records: [GuestWindowRecord] = []
    @Published private(set) var status = "Choose Refresh to list open windows."
    @Published private(set) var isLoading = false {
        didSet { if !isLoading { replies = nil } }
    }
    private(set) var didFocus = false
    private weak var session: HvfEngineSession?
    private let binding: [String]
    private var boot: Int
    private let logURL: URL
    private let reader: TailOffsetReader
    private var pending: HvfWindowInventoryRequest?
    private var focus: Focus?
    private var timer: Timer?
    private var replies: HvfRunLogWatch?

    // Watch just the outstanding request. The half-second timer still handles timeouts,
    // session changes and a log that can't be watched.
    private func observeReply() {
        guard timer != nil else { return }
        replies = HvfRunLogWatch(path: logURL.path) { [weak self] in
            if let self, self.replies != nil { self.poll() }
        }
    }

    private struct Focus {
        let target: String
        let command: String
        var deadline: Date
    }

    init(session: HvfEngineSession) {
        self.session = session
        binding = session.inputBinding
        boot = session.guestBoot
        logURL = session.config.runLogURL
        reader = TailOffsetReader(startingAt: TailOffsetReader.size(of: logURL) ?? 0)
    }

    deinit { timer?.invalidate() }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        refresh()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        invalidate("Closed")
    }

    @discardableResult
    func refresh() -> Bool {
        guard !isLoading, let (session, _) = read() else { return false }
        observeReply()
        guard requestList(session) else { return false }
        didFocus = false
        isLoading = true
        status = "Loading…"
        return true
    }

    private func requestList(_ session: HvfEngineSession) -> Bool {
        let request = HvfWindowInventoryRequest(now: session.guestNow())
        guard session.sendCtl(request.command) else {
            invalidate("Guest Tools isn’t connected. Try again after Windows finishes starting.")
            return false
        }
        pending = request
        return true
    }

    /// Only the explicit panel action writes this command. Older Tools reject the qualified form;
    /// never retry with a bare handle, which Windows could have given to a different process.
    @discardableResult
    func bringToFront(_ record: GuestWindowRecord) -> Bool {
        guard !isLoading, record.canBringToFront, records.contains(record), let session else { return false }
        // A held control line can outlive this panel and a pause. A poll can itself finish a paste
        // or replay queued input, so don't race either one through the catch-up poll.
        let inputPending = session.inputDriver.router.count > 0 || session.legacyPaste.pending != nil
        guard read() != nil else { return false }
        guard !inputPending, session.inputDriver.router.count == 0, session.legacyPaste.pending == nil else {
            status = "Wait for Windows to finish receiving input, then try again."
            return false
        }
        let command = "WINRESTORE focus:\(record.windowTarget):\(UUID().uuidString.lowercased())"
        observeReply()
        guard session.sendCtlAfterInput(command) else {
            invalidate("Couldn’t send the request to Windows. Choose Refresh to try again.")
            return false
        }
        didFocus = false
        focus = Focus(target: record.windowTarget, command: command, deadline: session.guestNow().addingTimeInterval(10))
        isLoading = true
        status = "Bringing the window to the front…"
        return true
    }

    /// Both log readers are bounded. Don't act on an old selection while either could still
    /// have a restart waiting, even if the session is already connected again.
    private func read() -> (HvfEngineSession, [String])? {
        guard let session, binding == session.inputBinding, let end = TailOffsetReader.size(of: logURL) else {
            invalidate(Self.disconnected)
            return nil
        }
        let caughtUp = session.catchUpForAppLaunch()
        let lines = reader.readNewLines(from: logURL)
        if boot != session.guestBoot || lines.contains(where: HvfSessionInputFailure.endsAgentInstance) {
            boot = session.guestBoot
            invalidate(Self.restarted)
            return nil
        }
        guard case .connected = session.connectionState, session.serviceStarted, !session.isLinuxGuest,
              binding == session.inputBinding, session.vmmControlAvailable, session.restartRequest == nil,
              !session.driveDisconnected, !session.agentSilenceNotice.agentOverdue else {
            invalidate(Self.disconnected)
            return nil
        }
        guard !session.pause.holdsInput, !session.guestAsleep, session.diskFullPath == nil else {
            invalidate("Resume Windows, then choose Refresh.")
            return nil
        }
        // An ordinary WINLIST can span reads. Never act on or confirm a switch from a backlog.
        if (pending == nil || focus != nil) && (!caughtUp || reader.offset < end) {
            invalidate("Windows is still catching up. Choose Refresh in a moment.")
            return nil
        }
        return (session, lines)
    }

    func poll() {
        guard isLoading || !records.isEmpty else { return }
        guard let (session, lines) = read(), isLoading else { return }
        let now = session.guestNow()
        if let focus {
            guard now < focus.deadline else { return invalidate(Self.unconfirmed) }
            if pending == nil {
                let prefix = "BVAGENT \(focus.command) -> "
                for line in lines {
                    if line.hasPrefix(prefix + "ERR") || line.hasPrefix("BVAGENT CMD \(focus.command) exit=") {
                        self.focus = nil
                        isLoading = false
                        status = "Window switch not confirmed. Check for an open dialog or update Guest Tools."
                        return
                    }
                    if line == prefix + "OK WINRESTORE" {
                        self.focus?.deadline = now.addingTimeInterval(3)
                        _ = requestList(session)
                        break
                    }
                }
                return
            }
        }
        guard let result = pending?.consume(lines: lines, now: now) else { return }
        pending = nil
        switch result {
        case let .success(listed):
            let windows = listed.filter { !$0.isTaskbar }
            if let focus {
                let front = listed.filter(\.isForeground)
                if front.count == 1, let only = front.first, only.windowTarget == focus.target,
                   !only.isMinimized, !only.isTaskbar, !only.isPopup {
                    didFocus = true
                    status = "The window is in front."
                } else if windows.contains(where: { $0.windowTarget == focus.target }) {
                    // SW_RESTORE is asynchronous. Repeat only the read, never the mutation.
                    replies = nil // Let the timer pace retries while Windows is still switching.
                    _ = requestList(session)
                    return
                } else {
                    status = Self.unconfirmed
                }
                self.focus = nil
            } else {
                status = windows.isEmpty ? "No windows are open in Windows."
                    : windows.count == 1 ? "1 open window." : "\(windows.count) open windows."
            }
            records = windows
            isLoading = false
        case let .failure(error):
            NSLog("Window list failed: %@", String(describing: error))
            invalidate(Self.message(error))
        }
    }

    static let restarted = "Windows restarted. Choose Refresh to reload the list."
    private static let disconnected = "Windows isn’t connected. Choose Refresh after Windows starts."
    static let unconfirmed = "Couldn’t confirm the window is in front. Choose Refresh to check."

    /// What the panel says for a failed list; the case name goes to the log only.
    static func message(_ error: HvfWindowInventoryError) -> String {
        switch error {
        case .restarted: return restarted
        case .resourceLimit: return "Windows has too many open windows to list."
        case .expired, .guestError, .malformedRecord, .duplicateHandle:
            return "Couldn’t get the window list from Windows. Choose Refresh to try again."
        }
    }

    private func invalidate(_ reason: String) {
        status = focus != nil && reason != Self.unconfirmed ? "Window switch not confirmed. " + reason : reason
        pending = nil
        focus = nil
        didFocus = false
        isLoading = false
        records = []
    }
}
