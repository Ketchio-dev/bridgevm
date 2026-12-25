import BridgeVMRuntimeIO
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
    /// The runner has leased the media.
    private(set) var ready = false
    private(set) var firstHelperPID: Int32?
    /// The guest boot whose helper runs now.
    private(set) var liveHelperGeneration: UInt64?
    private(set) var completion: HvfOwnedRunCompletion?
    private(set) var runnerExit: HvfOwnedRuntimeExit?
    private(set) var failure: NativeRuntimeStopFailure?
    private(set) var operation: HvfOwnedStopOperation?
    private let channel: HvfOwnedRuntimeChannel
    private let now: () -> TimeInterval
    private var eventTask: Task<Void, Never>?
    private var graceDeadline: TimeInterval?
    private var holdsAfterGrace = false
    private(set) var graceExpired = false
    private var forceDeadline: TimeInterval?
    private(set) var forceRequested = false
    private var cancelled = false
    private var serviceReady = false
    /// Windows got a microphone this run (HvfOwnedRuntimeSpawn.microphone).
    let microphone: Bool
    /// This run's input files as launched, emptied once it has ended.
    let typedInput: HvfTypedInputFiles
    private var guestRequestSent = false
    private var powerButtonPressed = false
    private var agentSilent = false
    private var pressedForSilence = false
    /// A waiting Stop's Windows restarted: when that new boot began, until Guest Tools starts in it.
    private var restartedBootAt: TimeInterval?
    private var outputEnded = false
    var onChange: (() -> Void)?
    var onDiagnostic: ((String) -> Void)?
    var teardownConfirmed: Bool { completion != nil && runnerExit != nil }

    init(_ spawn: HvfOwnedRuntimeSpawn, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        identity = spawn.identity; config = spawn.config; process = spawn.process; channel = spawn.channel
        microphone = spawn.microphone; self.now = now
        typedInput = HvfTypedInputFiles(config: config)
    }

    func activate(key: Data?) {
        let events = channel.start(key: key)
        eventTask = Task { [weak self] in
            for await event in events { self?.receive(event) }
            self?.outputDidEnd()
        }
        process.terminationHandler = { [weak self] _ in Task { @MainActor in self?.tick() } }
    }

    func requestStop(target: HvfOwnedRuntimeIdentity, operationID: UUID, allowGuestGrace: Bool = true,
                     afterGrace: HvfOwnedStopGraceEnd = .cancelRunner,
                     pressPowerButton: (@MainActor () -> Bool)? = nil) -> HvfOwnedStopAdmission {
        guard target == identity else { return .refused(.targetMismatch) }
        if let operation { return .existing(operation) }
        let time = now()
        let useGrace = allowGuestGrace && ready && completion == nil && runnerExit == nil
        let ticket = HvfOwnedStopOperation(operationID: operationID, target: identity, now: time,
            deadline: time + (useGrace ? Self.guestGrace : 0) + Self.completionObservation,
            phase: useGrace ? .guestGrace : .cancelling)
        operation = ticket // Publish admission before invoking any effect or callback.
        holdsAfterGrace = useGrace && afterGrace == .offerForceStop
        if useGrace {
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
        guard target.operationID == operation?.operationID else { return .refused(.operationChanged) }
        guard let operation, waitsForGuestShutdown else { return .refused(.notWaiting) }
        graceDeadline = nil; forceRequested = true
        if serviceReady {
            let limit = now() + Self.forcedGuestWindow
            let deadline = holdsAfterGrace ? limit
                : min(limit, operation.observation.deadlineUptime - Self.completionObservation)
            forceDeadline = deadline
            if holdsAfterGrace { // the held Stop had no deadline; the escalation has one
                operation.update(phase: .cancelling, deadline: deadline + Self.completionObservation,
                                 exit: runnerExit, failure: failure)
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
              holdsAfterGrace || now() < deadline, !cancelled, failure == nil, completion == nil,
              runnerExit == nil, process.isRunning else { return false }
        return true
    }
    var guestStopRequested: Bool { guestRequestSent || powerButtonPressed }

    /// Set by this boot generation's `SERVICE start`; a guest reset record drops it, so an unsent request waits.
    func guestServiceReady() { serviceReady = true; restartedBootAt = nil; requestGuestIfReady() }
    func guestServiceLost() {
        serviceReady = false; guestRequestSent = false
        // A waiting Stop's request or press went to the boot that ended.
        if waitsForGuestShutdown { restartedBootAt = now(); powerButtonPressed = false; pressedForSilence = false }
    }

    func tick() {
        if runnerExit == nil, !process.isRunning {
            runnerExit = HvfOwnedRuntimeExit(identity: identity, process: process)
        }
        let time = now()
        if let deadline = graceDeadline, time >= deadline {
            if holdsAfterGrace { graceExpired = true } else { cancelRunner() }
        }
        if let deadline = forceDeadline, time >= deadline { cancelRunner() }
        if let operation, !awaitsUserDecision, !teardownConfirmed, time >= operation.observation.deadlineUptime {
            recordFailure(.deadlineExceeded)
        }
        if outputEnded, completion == nil, runnerExit != nil { recordFailure(.runnerExitedWithoutComplete) }
        refresh()
        onChange?()
    }

    func receive(_ event: HvfOwnedRunEvent) {
        switch event {
        case .ready: ready = true
        case let .helperStarted(pid, generation):
            liveHelperGeneration = generation
            if firstHelperPID == nil { firstHelperPID = pid }
        case .helperReaped: liveHelperGeneration = nil
        case let .complete(failure):
            completion = .init(failure: failure)
            graceDeadline = nil; forceDeadline = nil
        }
        tick()
    }

    func outputDidEnd() { outputEnded = true; tick() }

    /// A live helper confirmed by this runner's events, not just a retained PID.
    var activeHelperGeneration: UInt64? {
        operation == nil && process.isRunning ? liveHelperGeneration : nil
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
        guard graceDeadline != nil, serviceReady, !guestRequestSent, runnerExit == nil else { return }
        guestRequestSent = true
        sendGuest(.shutdown)
    }

    private func sendGuest(_ command: HvfGuestStopCommand) {
        do {
            try HvfControlFileAppend.appendLine(command.line, to: config.ctlFilePath)
            onDiagnostic?("Guest \(command.line) sent; waiting for Windows to turn off")
        } catch {
            onDiagnostic?("Guest control file unavailable; stopping the VM process")
            cancelRunner()
        }
    }

    private func cancelRunner() {
        guard !cancelled, completion == nil, let operation else { return }
        let limit = now() + Self.completionObservation
        // A held Stop has had no deadline, so its cancellation gets one; a Force Stop already set its own.
        let deadline = holdsAfterGrace && forceDeadline == nil ? limit
            : min(operation.observation.deadlineUptime, limit)
        cancelled = true; graceDeadline = nil; forceDeadline = nil
        operation.update(phase: .cancelling, deadline: deadline, exit: runnerExit, failure: failure)
        channel.sendStop()
    }

    private func recordFailure(_ value: NativeRuntimeStopFailure) {
        // A later clean end cannot rewrite an earlier missed deadline.
        if failure == nil { failure = value }
    }

    private func refresh() {
        guard let operation else { return }
        if completion?.failure != nil { recordFailure(.cleanupFailed) }
        let phase: NativeRuntimeStopObservation.Phase
        if failure != nil { phase = .unconfirmed }
        else if teardownConfirmed { phase = .completed }
        else if completion != nil { phase = .awaitingRunnerExit }
        else if graceDeadline != nil { phase = .guestGrace }
        else { phase = .cancelling }
        operation.update(phase: phase, exit: runnerExit, failure: failure)
    }

    func closeOwnerChannel() { channel.close() }
    deinit { eventTask?.cancel(); channel.close() }
}

struct HvfOwnedRunCompletion: Equatable, Sendable {
    let failure: String?
}

/// The files a run's typing went through: `input.ctl` (the VMM keyboard, which takes a Windows password at the
/// sign-in screen as `KEY text-hex:`) and the guest control file (Guest Tools typing as base64 `TEXTINPUT`).
/// As they were at launch; the settings may point elsewhere since.
struct HvfTypedInputFiles {
    private let paths: [String]

    init(config: HvfEngineConfig) {
        paths = [config.evidenceDir + "/input.ctl", config.ctlFilePath]
    }

    /// Empties them, once the runner and its helper are gone.
    func forget() { for path in paths { truncate(path, 0) } }
}
