import Foundation

/// Pause and Resume for one VM. input.ctl `PAUSE` parks every vCPU and holds the devices' clocks;
/// `RESUME` runs them again, with guest time continuing where it stopped (the probe's pause_gate).
/// The probe answers on run.log (`BVPAUSE paused`, `BVPAUSE resumed …`, `BVPAUSE refused: …`), and
/// the session shows what it last said, so a reattached app reads the helper's real state too.
/// A full drive under the VM's disk pauses the VM on its own (`BVSTORAGE full …` first): Windows' writes
/// wait instead of failing, and a Resume while the drive is still full is answered paused again.
enum HvfPauseState: Equatable {
    case running
    /// `PAUSE` sent at `sentAt` (`ownedStartNow`); the probe has not answered yet.
    case pausing(sentAt: TimeInterval)
    case paused
    /// `RESUME` sent at `sentAt`; the probe has not answered yet.
    case resuming(sentAt: TimeInterval)
    /// `SUSPEND` sent (`suspendSentAt`): the VM process ends once Windows is saved, or says why it runs on (HvfSuspend).
    case suspending

    /// Guest input is ignored from the press of Pause until the guest runs again.
    var holdsInput: Bool { self != .running }
    /// The display shows "▶ Resume" and Resume is offered.
    var showsResume: Bool {
        switch self {
        case .pausing, .paused: return true
        case .running, .resuming, .suspending: return false
        }
    }
}

/// Host uptime with the paused stretches left out, as the probe's vm_clock is for the devices. The app's
/// deadlines for guest answers (input receipts and the release cleanup, window inventory, guest
/// commands) run on it, so a pause never uses up the time the guest has to answer.
struct HvfGuestRunClock {
    private var excluded: TimeInterval = 0
    private var heldSince: Date?

    func now(host: Date) -> Date { (heldSince ?? host).addingTimeInterval(-excluded) }

    /// Held from the press of Pause until the guest runs again (`HvfPauseState.holdsInput`).
    mutating func hold(_ held: Bool, host: Date) {
        if held {
            if heldSince == nil { heldSince = host }
        } else if let since = heldSince {
            excluded += max(0, host.timeIntervalSince(since))
            heldSince = nil
        }
    }
}

enum HvfPauseOutcome: Equatable {
    case requested
    case refused(String)

    var message: String? {
        if case let .refused(text) = self { return text }
        return nil
    }
}

extension HvfEngineSession {
    static let pauseCommand = "PAUSE"
    static let resumeCommand = "RESUME"
    /// The probe parks every vCPU within 2 s (`PARK_TIMEOUT`) or refuses; one it never answers (a
    /// helper without Pause, or one that ended) is dropped after this long.
    static let pauseAnswerTimeout: TimeInterval = 5
    static let diskFullNotice = "Windows is paused because your Mac’s disk is full. Free up space on your Mac, then choose Resume."
    /// The same for a VM on another drive (`path=` is not the startup disk): that is the one to free up.
    static func fullDriveNotice(_ drive: String) -> String {
        "Windows is paused because “\(drive)”, the drive with this VM, is full. Free up space on it, then choose Resume."
    }

    /// The clock for the app's deadlines on guest answers (HvfGuestRunClock).
    func guestNow() -> Date { guestRunClock.now(host: hostNow()) }

    /// Pause and Restart. A VM being suspended ends by itself once it is saved.
    var pauseAvailable: Bool {
        guard vmmControlAvailable, !runtimeStartupWorkerPending, pause != .suspending else { return false }
        // The first helper reads early commands. A replacement skips them, and the runner can
        // announce it before run.log's reset and BVINPUT open reach vmmControlAvailable.
        guard let controller = ownedController, controller.firstHelperPID != nil else { return true }
        return controller.liveHelperGeneration == helperLogGeneration
    }

    /// Pause, or Resume when paused: the toolbar's and the menu's one button.
    @discardableResult
    func togglePause() -> HvfPauseOutcome {
        pause.showsResume ? requestResume() : requestPause()
    }

    func requestPause(admit: (() throws -> Void)? = nil) -> HvfPauseOutcome {
        guard pause == .running else { return .refused("The VM is already pausing or paused.") }
        guard pauseAvailable else { return .refused("Only a running VM can be paused.") }
        guard sendHoldingInput(Self.pauseCommand, admit: admit) else {
            return .refused("Couldn’t send the pause request to the VM.")
        }
        pause = .pausing(sentAt: ownedStartNow())
        pauseNotice = nil
        append(.unknown("pause requested"))
        return .requested
    }

    /// Sends a command that stops the guest, with every held key and button released first.
    func sendHoldingInput(_ command: String, admit: (() throws -> Void)?) -> Bool {
        // Write HID key-ups and the command together. A busy or replaced channel must not forget
        // a physical key that still needs its release. Do not run a full log poll here.
        let releases = inputDriver.router.legacyHeldKeys.map { "KEY " + HvfModifierChord.up + $0 }
        let gamepad = gamepadReport == HvfGamepadReport() ? [] : [HvfGamepadReport().command]
        let batch = (releases + gamepad + [command]).joined(separator: "\n")
        guard appendRunControl(batch, admit: { [self] in
            try admit?()
            cancelPendingPaste("input target changed")
            inputDriver.cancelTarget(beforePause: { [self] line in sendCtl(line) })
            // Ordered cleanup owns its releases even during fallback. Only the VMM's held buttons need mouse-ups.
            let buttons = inputDriver.router.legacyHeldButtons
            frameSource.discardPointerInput(keeping: buttons)
            if config.usesSecondDisplay { secondDisplay.frameSource.discardPointerInput(keeping: buttons) }
            try admit?()
        }) else { return false }
        for line in releases { _ = inputDriver.allowLegacyWrite(line, binding: inputBinding) }
        gamepadReport = HvfGamepadReport()
        gamepadOwner = nil
        heldKeys = HvfHeldKeys()
        return true
    }

    var beingSuspended: String { guestText("Windows is being suspended. Start it again when that finishes.") }

    func requestResume(admit: (() throws -> Void)? = nil) -> HvfPauseOutcome {
        switch pause {
        case .running: return .refused("The VM is already running.")
        case .resuming: return .requested
        case .suspending: return .refused(beingSuspended)
        case .pausing, .paused:
            guard appendRunControl(Self.resumeCommand, admit: admit) else {
                return .refused("Couldn’t send the resume request to the VM.")
            }
            pause = .resuming(sentAt: ownedStartNow())
            pauseNotice = nil
            return .requested
        }
    }

    /// Stop, Force Stop, quit and Restart: a paused Windows cannot shut down or restart, so it runs
    /// first. (The probe also resumes on its own before a host stop, SIGTERM included.)
    func resumeBeforeStop() {
        guard pause.showsResume else { return }
        _ = requestResume()
    }

    /// An app that attaches to a running helper reads its run.log from the start, so it knows when
    /// the app that started the helper left it paused: the VM runs again. A helper that is not
    /// paused gets nothing.
    func resumeAfterReattach() {
        guard pause.showsResume else { return }
        _ = requestResume()
    }

    /// A `BVPAUSE` line from run.log.
    func pauseReported(_ line: String) {
        let words = line.split(separator: " ", maxSplits: 2)
        guard words.count >= 2, words[0] == "BVPAUSE" else { return }
        switch words[1] {
        case "paused" where diskFullPath != nil: // also the answer to a RESUME while the drive is still full
            let drive = diskFullPath.flatMap(HvfVMDrive.name(mountPoint:))
            // Until a successful Resume the VM still has disk writes waiting for space.
            pause = .paused
            pauseNotice = drive.map(Self.fullDriveNotice) ?? Self.diskFullNotice
            lowSpaceNotice.pausedForFullDrive(drive)
        case "paused":
            if case .resuming = pause { return } // a RESUME already went after it
            pause = .paused
        case "resumed":
            diskFullPath = nil
            pause = .running
            pauseNotice = nil // a disk-full notice is over once Windows runs (also when another app resumed it)
        case "refused:":
            diskFullPath = nil
            pause = .running
            pauseNotice = "The VM couldn’t pause and is still running."
        default:
            return
        }
    }

    /// `BVSTORAGE full errno=… free=… path=<mount point>`: the probe pauses the VM for that full drive next.
    func storageReported(_ line: String) {
        guard line.hasPrefix("BVSTORAGE full ") else { return }
        diskFullPath = line.range(of: " path=").map { String(line[$0.upperBound...]) } ?? ""
    }

    /// A guest reset or a run's start or end: nothing is paused any more.
    func pauseEnded() {
        diskFullPath = nil
        suspendSentAt = nil
        if pause != .running { pause = .running }
        if pauseNotice != nil { pauseNotice = nil }
    }

    /// A `PAUSE` or `RESUME` nothing answered: the last state the probe reported stands.
    func expireUnansweredPause() {
        switch pause {
        case let .pausing(sentAt) where ownedStartNow() - sentAt >= Self.pauseAnswerTimeout:
            pause = .running
            pauseNotice = "The VM didn’t respond to the pause request and is still running."
        case let .resuming(sentAt) where ownedStartNow() - sentAt >= Self.pauseAnswerTimeout:
            pause = .paused
            pauseNotice = "The VM didn’t respond to the resume request. Try Resume again."
        case .suspending where suspendSentAt.map({ ownedStartNow() - $0 >= Self.pauseAnswerTimeout }) == true:
            suspendSentAt = nil
            pause = .running
            pauseNotice = "The VM hasn’t responded to the suspend request. It is still running, but may still suspend."
        default:
            break
        }
    }
}
