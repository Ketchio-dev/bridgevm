import Darwin
import Foundation

/// What a guest-grace stop does when the grace ends and Windows is still running.
enum HvfOwnedStopGraceEnd: Sendable {
    /// The CLI's bounded stop: request runner cancellation (180 s, then 12 s to observe cleanup).
    case cancelRunner
    /// The app's Stop and quit: keep waiting; only an explicit Force Stop ends the run.
    case offerForceStop
}

@MainActor
final class HvfOwnedRunController {
    let identity: HvfOwnedRuntimeIdentity
    let config: HvfEngineConfig
    let process: Process
    private(set) var ledger: HvfOwnedRuntimeLedger
    private(set) var runnerExit: HvfOwnedRuntimeExit?
    private(set) var failure: NativeRuntimeStopFailure?
    private(set) var operation: HvfOwnedStopOperation?
    private let channel: HvfOwnedRuntimeChannel
    private let guestShutdown: HvfOwnedGuestShutdown
    private let now: () -> TimeInterval
    private var eventObserver: HvfOwnedRuntimeEventObserver?
    private var graceDeadline: TimeInterval?
    private var holdsAfterGrace = false
    private(set) var graceExpired = false
    private var forceDeadline: TimeInterval?
    private var forceRequested = false
    let supervisionForceOperationID = UUID()
    private var cancelled = false
    private var serviceReady = false
    /// Windows got a microphone this run (HvfOwnedRuntimeSpawn.microphone).
    var microphone = false
    /// This run's input files as launched, emptied once it has ended.
    let typedInput: HvfTypedInputFiles
    private var guestRequestSent = false
    private var guestBootGeneration = 0
    private var powerButtonPressed = false
    private var agentSilent = false
    private var pressedForSilence = false
    /// A waiting Stop's Windows restarted: when that new boot began, until Guest Tools starts in it.
    private var restartedBootAt: TimeInterval?
    private var guestEffectsPending = 0
    private var outputEnded = false
    private var protocolValid = true
    private var teardownConfirmedAt: TimeInterval?
    var onChange: (() -> Void)?
    var onDiagnostic: ((String) -> Void)?
    var teardownConfirmed: Bool { protocolValid && outputEnded && guestEffectsPending == 0 && ledger.complete != nil && runnerExit != nil }

    init(identity: HvfOwnedRuntimeIdentity, config: HvfEngineConfig, process: Process,
         manifestSHA256: String, channel: HvfOwnedRuntimeChannel,
         guestShutdown: HvfOwnedGuestShutdown,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.identity = identity; self.config = config; self.process = process
        ledger = .init(identity: identity, manifestSHA256: manifestSHA256)
        self.channel = channel; self.guestShutdown = guestShutdown; self.now = now
        typedInput = HvfTypedInputFiles(config: config)
    }

    func activate(helloFrame: Data) {
        eventObserver = HvfOwnedRuntimeEventObserver(events: channel.events, process: process,
            receive: { [weak self] in self?.receive($0) }, terminated: { [weak self] in self?.tick() })
        channel.start(helloFrame: helloFrame)
    }

    func requestStop(target: HvfOwnedRuntimeIdentity, operationID: UUID, allowGuestGrace: Bool = true,
                     afterGrace: HvfOwnedStopGraceEnd = .cancelRunner,
                     pressPowerButton: (@MainActor () -> Bool)? = nil) -> HvfOwnedStopAdmission {
        guard target == identity else { return .refused(.targetMismatch) }
        if let operation { return .existing(operation) }
        let time = now()
        let useGrace = allowGuestGrace && ledger.ready && ledger.complete == nil && failure == nil && runnerExit == nil
        let phase: NativeRuntimeStopObservation.Phase = useGrace ? .guestGrace : .cancelling
        let ticket = HvfOwnedStopOperation(operationID: operationID, target: identity, now: time,
            deadline: time + (useGrace ? Self.guestGrace : 0) + Self.completionObservation, phase: phase)
        operation = ticket // Publish admission before invoking any effect or callback.
        holdsAfterGrace = useGrace && afterGrace == .offerForceStop
        do { try ledger.admitStop(operationID: operationID) }
        catch { recordFailure(.protocolInvalid) }
        if ledger.complete != nil { refresh() }
        else if useGrace {
            graceDeadline = time + Self.guestGrace
            requestGuestIfReady()
            if !serviceReady, let pressPowerButton { pressGuestPowerButton(pressPowerButton) }
        } else { cancelRunner() }
        tick()
        return .accepted(ticket)
    }

    /// With the guest agent ready, Windows is told to close its apps without asking and turn off;
    /// the runner is cancelled if it is still running after `forcedGuestWindow`. Without the agent the
    /// runner is cancelled at once (the helper still persists vars and disk on TERM).
    func requestForceStop(_ target: HvfForceStopTarget) -> HvfForceStopResult {
        guard target.identity == identity else { return .refused(.targetChanged) }
        guard target.operationID == (operation?.operationID ?? supervisionForceOperationID) else {
            return .refused(.operationChanged)
        }
        if canForceAfterSupervisionLoss {
            if operation == nil {
                _ = requestStop(target: identity, operationID: target.operationID)
            }
            cancelRunnerAfterSupervisionLoss()
            tick()
            return .requested
        }
        guard let operation, waitsForGuestShutdown else { return .refused(.notWaiting) }
        graceDeadline = nil; forceRequested = true
        if serviceReady {
            let time = now(), limit = time + Self.forcedGuestWindow
            let deadline = holdsAfterGrace ? limit
                : min(limit, operation.observation.deadlineUptime - Self.completionObservation)
            forceDeadline = deadline
            if holdsAfterGrace { // the held Stop had no deadline; the escalation has one
                operation.update(phase: .cancelling, deadline: deadline + Self.completionObservation,
                                 complete: ledger.complete, exit: runnerExit, failure: failure)
            }
            sendGuest(.forceShutdown)
        } else { cancelRunner() }
        tick()
        return .requested
    }

    /// A held Stop past its grace: Windows may have cancelled its shutdown (an app held it and the user
    /// chose Cancel), and nothing would ask again. Asks once more, as the Stop did, and the grace starts over.
    func askGuestAgain(pressPowerButton: (@MainActor () -> Bool)?) -> Bool {
        guard waitsForGuestShutdown, graceExpired else { return false }
        graceExpired = false
        graceDeadline = now() + Self.guestGrace
        if serviceReady {
            guestShutdown.allowAgain(.shutdown) // on the same queue, so it comes before the request
            guestRequestSent = false
            requestGuestIfReady()
        }
        if !serviceReady || agentSilent, let pressPowerButton {
            pressGuestPowerButton(pressPowerButton)
        }
        tick()
        return true
    }

    /// From each poll: a keepalive to the guest agent is overdue (HvfAgentSilenceNotice.agentOverdue). Signing
    /// out of Windows ends the agent, which runs with the user's token, so a Stop's request to it may never
    /// run: while a Stop waits, the power button is pressed too, once, as without the agent.
    func guestAgentSilence(_ silent: Bool, pressPowerButton: @MainActor () -> Bool) {
        agentSilent = silent
        // A Stop that Windows' restart overtook: the new boot may wait at the sign-in screen, where Guest Tools
        // doesn't start, so past the agent's start time (HvfAgentSilenceNotice.readyTimeout) the power button
        // is pressed, as for a Stop without the agent.
        if let since = restartedBootAt, !serviceReady, waitsForGuestShutdown,
           now() - since >= HvfAgentSilenceNotice.readyTimeout {
            restartedBootAt = nil
            pressGuestPowerButton(pressPowerButton)
            return
        }
        guard silent, serviceReady, waitsForGuestShutdown, !powerButtonPressed, !pressedForSilence else { return }
        pressedForSilence = true
        pressGuestPowerButton(pressPowerButton)
    }

    /// A Stop is waiting for Windows to shut itself down: Windows still runs and takes input, and the
    /// Stop may still be escalated. A held Stop stays so after its grace; Force Stop or cancellation ends it.
    var waitsForGuestShutdown: Bool {
        guard let operation, operation.observation.phase == .guestGrace, let deadline = graceDeadline,
              holdsAfterGrace || now() < deadline, !cancelled, failure == nil, ledger.complete == nil,
              runnerExit == nil, process.isRunning else { return false }
        return true
    }
    var guestStopRequested: Bool { guestRequestSent || powerButtonPressed }

    /// Set by this boot generation's `SERVICE start`; a guest reset record drops it, so an unsent request waits.
    func guestServiceReady() { serviceReady = true; restartedBootAt = nil; requestGuestIfReady() }
    func guestServiceLost() {
        serviceReady = false; guestRequestSent = false
        guestBootGeneration += 1
        guestShutdown.beginGuestBoot()
        // A waiting Stop's request or press went to the boot that ended.
        if waitsForGuestShutdown { restartedBootAt = now(); powerButtonPressed = false; pressedForSilence = false }
    }

    func tick() {
        if runnerExit == nil, !process.isRunning {
            runnerExit = HvfOwnedRuntimeExit(identity: identity, process: process)
            guestShutdown.close()
        }
        if let deadline = graceDeadline, now() >= deadline, ledger.complete == nil {
            if holdsAfterGrace { graceExpired = true } else { cancelRunner() }
        }
        if let deadline = forceDeadline, now() >= deadline, ledger.complete == nil { cancelRunner() }
        let observedAt = now()
        if teardownConfirmed, teardownConfirmedAt == nil { teardownConfirmedAt = observedAt }
        if let ticket = operation, !awaitsUserDecision,
           (teardownConfirmedAt ?? observedAt) >= ticket.observation.deadlineUptime {
            recordFailure(.deadlineExceeded)
        }
        if outputEnded, ledger.complete == nil, runnerExit != nil { recordFailure(.runnerExitedWithoutComplete) }
        refresh()
        onChange?()
    }

    func receive(_ event: HvfOwnedRuntimeChannelEvent) {
        switch event {
        case let .message(message):
            do {
                try ledger.accept(message)
                if message.kind == "cleanupUnconfirmed" { recordFailure(.cleanupUnconfirmed) }
                if ledger.complete != nil { graceDeadline = nil; forceDeadline = nil; guestShutdown.close() }
            } catch {
                protocolValid = false; recordFailure(.protocolInvalid); channel.close(); guestShutdown.close()
                onDiagnostic?("Owned runtime protocol rejected; cleanup remains unconfirmed")
            }
        case .eof:
            outputEnded = true
        case .failed:
            outputEnded = true; protocolValid = false; recordFailure(.channelFailed)
            onDiagnostic?("Owned runtime channel failed; cleanup remains unconfirmed")
        }
        tick()
    }

    /// A live helper confirmed by this runner's event stream, not just a retained PID.
    var activeHelperGeneration: UInt64? {
        guard !outputEnded, failure == nil, operation == nil, runnerExit == nil,
              process.isRunning, process.processIdentifier == identity.processID else { return nil }
        return ledger.liveHelperGeneration
    }

    var supervisionLost: Bool { failure == .channelFailed || failure == .protocolInvalid }
    var canForceAfterSupervisionLoss: Bool {
        supervisionLost && !forceRequested && runnerExit == nil && process.isRunning
            && process.processIdentifier == identity.processID
    }

    /// A held Stop has no deadline until the user escalates; Windows may be waiting on an app.
    private var awaitsUserDecision: Bool { holdsAfterGrace && !forceRequested && !cancelled }

    /// Without the agent (login screen, early boot, signed out) Windows still honours its ACPI power button and shuts
    /// down as for `shutdown.exe /s`. The grace and Force Stop stay as they are, and the agent's request
    /// still follows if the agent becomes ready while Windows is running.
    private func pressGuestPowerButton(_ press: @MainActor () -> Bool) {
        powerButtonPressed = press()
        onDiagnostic?(powerButtonPressed ? "Guest agent not ready or not answering; pressed the guest's ACPI power button"
            : "Guest power button unavailable; waiting for the guest agent")
    }

    private func requestGuestIfReady() {
        guard operation != nil, graceDeadline != nil, serviceReady, !guestRequestSent,
              runnerExit == nil, ledger.complete == nil else { return }
        guestRequestSent = true
        sendGuest(.shutdown)
    }

    private func sendGuest(_ command: HvfGuestStopCommand) {
        guestEffectsPending += 1
        let token = identity.token, generation = guestBootGeneration
        guestShutdown.request(command) { [weak self] delivered in
            Task { @MainActor [weak self] in
                guard let self, self.identity.token == token else { return }
                self.guestEffectsPending -= 1
                guard generation == self.guestBootGeneration else { self.tick(); return }
                let waiting = command == .shutdown ? self.graceDeadline != nil : self.forceDeadline != nil
                guard waiting, !self.cancelled, self.runnerExit == nil, self.ledger.complete == nil else {
                    self.tick(); return
                }
                if delivered { self.onDiagnostic?("Guest \(command.line) delivered; waiting for supervised cleanup") }
                else {
                    self.onDiagnostic?("Guest control ownership unavailable; requesting owned runtime cancellation")
                    self.cancelRunner()
                }
                self.tick()
            }
        }
    }

    private func cancelRunner() {
        guard !cancelled, ledger.complete == nil, let operation else { return }
        let limit = now() + Self.completionObservation
        // A held Stop has had no deadline, so its cancellation gets one; a Force Stop already set its own.
        let deadline = holdsAfterGrace && forceDeadline == nil ? limit
            : min(operation.observation.deadlineUptime, limit)
        if supervisionLost {
            // EOF (or the runner's failed event write) presses the guest power button and waits
            // up to 60 s. Only an explicit Force Stop may interrupt that grace with SIGTERM.
            graceDeadline = nil; forceDeadline = nil; guestShutdown.close(); channel.close()
            return
        }
        cancelled = true; graceDeadline = nil; forceDeadline = nil; guestShutdown.close()
        operation.update(phase: .cancelling, deadline: deadline, complete: ledger.complete,
                         exit: runnerExit, failure: failure)
        do {
            try channel.sendStop(.init(schemaVersion: 1, kind: "stop",
                runToken: identity.token.uuidString.lowercased(), sequence: 1,
                operationID: operation.operationID.uuidString.lowercased()))
        } catch HvfOwnedRuntimeProtocolError.channelClosed {
            // The worker may already have queued a valid COMPLETE and EOF. Drain before deciding.
        } catch { recordFailure(.channelFailed); channel.close() }
    }

    private func cancelRunnerAfterSupervisionLoss() {
        forceRequested = true; cancelled = true
        graceDeadline = nil; forceDeadline = nil; guestShutdown.close(); channel.close()
        // Only this retained Process, never a PID lookup or an attached VM.
        if process.isRunning, process.processIdentifier == identity.processID { process.terminate() }
    }

    private func recordFailure(_ value: NativeRuntimeStopFailure) {
        // A later cleanup receipt cannot rewrite an earlier missed deadline or invalid transport.
        if failure == nil { failure = value }
    }

    private func refresh() {
        guard let operation else { return }
        if ledger.complete?.failed == true { recordFailure(.cleanupFailed) }
        let phase: NativeRuntimeStopObservation.Phase
        if failure != nil { phase = .unconfirmed }
        else if teardownConfirmed { phase = .completed }
        else if ledger.complete != nil { phase = .awaitingRunnerExit }
        else if graceDeadline != nil { phase = .guestGrace }
        else { phase = .cancelling }
        operation.update(phase: phase, complete: ledger.complete, exit: runnerExit, failure: failure)
        if teardownConfirmed { channel.close(); guestShutdown.close() }
    }

    func closeOwnerChannel() { channel.close(); guestShutdown.close() }
    deinit { eventObserver?.cancel(); channel.close(); guestShutdown.close() }
}

/// Retains the existing event task without retaining its controller through callbacks.
struct HvfOwnedRuntimeEventObserver: Sendable {
    private let task: Task<Void, Never>

    @MainActor
    init(events: AsyncStream<HvfOwnedRuntimeChannelEvent>, process: Process,
         receive: @escaping @MainActor @Sendable (HvfOwnedRuntimeChannelEvent) -> Void,
         terminated: @escaping @MainActor @Sendable () -> Void) {
        task = Task {
            for await event in events { receive(event) }
        }
        process.terminationHandler = { _ in Task { @MainActor in terminated() } }
    }

    func cancel() { task.cancel() }
}

/// The files a run's typing went through: `input.ctl` (the VMM keyboard, which takes a Windows password at the
/// sign-in screen as `KEY text-hex:`) and the guest control file (Guest Tools typing as base64 `TEXTINPUT`).
/// Taken as they were at launch; once the run has ended they are emptied, and only those same files: a path the
/// settings point at since, or a file that replaced one, is someone else's.
struct HvfTypedInputFiles {
    private let files: [(path: String, device: dev_t, inode: ino_t)]

    init(config: HvfEngineConfig) {
        let input = URL(fileURLWithPath: config.evidenceDir).appendingPathComponent("input.ctl").path
        files = [input, config.ctlFilePath].compactMap { path in
            var value = stat()
            guard lstat(path, &value) == 0, value.st_mode & S_IFMT == S_IFREG else { return nil }
            return (path, value.st_dev, value.st_ino)
        }
    }

    /// After the runner and its helper are gone; emptied in place.
    func forget() {
        for file in files {
            let descriptor = open(file.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { continue }
            defer { close(descriptor) }
            var actual = stat()
            guard fstat(descriptor, &actual) == 0, actual.st_dev == file.device, actual.st_ino == file.inode,
                  actual.st_mode & S_IFMT == S_IFREG, actual.st_uid == geteuid(), actual.st_nlink == 1,
                  actual.st_size > 0 else { continue }
            _ = ftruncate(descriptor, 0)
        }
    }
}
