import Foundation
import Combine
import BridgeVMRuntimeIO
#if canImport(AppKit)
import AppKit
#endif

/// Main-actor owner of the observable state, run transitions and ordered poll cycle.
/// Session/ contains the feature-specific policies; file operations live in BridgeVMRuntimeIO.
@MainActor
final class HvfEngineSession: ObservableObject {
    @Published var config: HvfEngineConfig {
        didSet {
            // Advanced Controls can start a different guest in this same session. Late receipts
            // still belong to the old editor, not the one for the newly selected disk and vars.
            if !oldValue.targetDiskPath.utf8.elementsEqual(config.targetDiskPath.utf8)
                || !oldValue.uefiVarsPath.utf8.elementsEqual(config.uefiVarsPath.utf8) {
                keyboardDraft = HvfKeyboardDraft()
                submittedKeyboardDraft = nil
            }
            runtimeConfigurationChanged()
        }
    }
    @Published var connectionState: HvfConnectionState = .stopped {
        didSet {
            updateSleepPrevention()
            // The snapshot card's last result is about the VM as it was before this start.
            if oldValue == .stopped, connectionState != .stopped { snapshotModel.clearResult() }
            if connectionState == .stopped { appWindowsPending = nil } // the run that restarted Windows ended
        }
    }
    let heartbeat = HvfRuntimeHeartbeat() // publishes the per-poll heartbeat age apart from the session
    let shareRootNotice = HvfShareRootNotice()
    let diskSyncNotice = HvfDiskSyncNotice()
    let lowSpaceNotice = HvfLowSpaceNotice() // the drive with the VM's disk is nearly full
    var freeSpace: @Sendable (URL) -> Int64? = { HvfImportSpace.available($0) }
    let bootFailureNotice = HvfBootFailureNotice()
    let snapshotModel = HvfWindowsSnapshotModel()
    @Published var quickSnapshotNotice: String?
    let agentUpdateNotice = HvfAgentUpdateNotice()
    let fileDrops = HvfFileDropQueue() // Finder drops copied to the guest Desktop
    let clipboardImageNotice = HvfClipboardImageNotice()
    let portForwardNotice = HvfPortForwardNotice()
    let audioNotice = HvfAudioNotice()
    let camera = HvfMacCamera()
    let agentSilenceNotice = HvfAgentSilenceNotice() // the guest agent is not there (HvfEngineSessionAgentSilence)
    @Published var events: [BvAgentEvent] = []
    @Published var driveDisconnected = false // the drive with this run's disk was unmounted (HvfDriveDisconnect)
    @Published var guestToolsMessage: String?
    @Published var guestToolsPreparing = false
    var guestToolsServiceStarts = 0 // not reset by a Windows restart during preparation
    var guestToolsSeenOnDiscardableDisk = false // survives Windows restart, not a new run
    var guestToolsRepairRemovedMarker = false
    @Published var guestToolsDownloadPercent: Int?
    @Published var guestToolsDriveAttached = false // this run's VMM attached the BVTOOLS drive (BVGUESTTOOLS attached)
    var pendingDisplayDriver: HvfDisplayDriverFlag.Pending?
    @Published var displayDriverFlagMessage: String? // why HvfDisplayDriverFlag could not save yet
    @Published var hostSettingsSaveMessage: String? // why a setting changed while Windows ran is not saved yet
    @Published var displayDriverNoticeDismissed = false // per VM, only for this app session
    @Published var displayDriverRestartRequired = false
    @Published var displayDriverUnbound = false
    @Published var displayDriverUnboundDismissed = false
    @Published var displayDriverRestarting = false
    @Published var displayShowedFrame = false // the display window has shown this run's first frame
    #if canImport(AppKit)
    /// The guest frames every display view of this session shows: the VM window's and the app windows'.
    lazy var frameSource = HvfFramebufferFrameSource(session: self)
    lazy var secondDisplay = HvfSecondDisplay(session: self)
    var guestSecondDisplay = false // the agent takes DISPLAY2 (HvfSecondDisplay)
    #endif
    /// Why Restart Now didn't restart: refused before the shutdown, or the start after it refused.
    @Published var displayDriverRestartNote: String?
    @Published var graphics3DNoticeDismissedRun: UUID?
    @Published var nestedUnavailable = false
    @Published var nestedNotice: String?
    var usingNestedVirtualization: Bool {
        isLinuxGuest && config.nestedVirtualization && !nestedUnavailable
    }
    @Published var graphics3DStatus: HvfGraphics3DStatus = .requested
    var repoRoot: URL
    weak var library: LibraryModel?
    var workAdmission: LibraryWorkAdmission?
    var reservedWorkAdmission: (@MainActor (UUID, Bool) -> String?)?
    var onConfigurationPersisted: (@MainActor (_ previous: VMConfig, _ saved: VMConfig) -> Void)? // library rebind + reload
    var guiStartOperation: HvfGUIStartOperation?
    var guiStartExecution: HvfGUIStartExecution?
    var guiStartCleanupOnly = false
    var guiStartWorker: HvfGUIStartExecution.Worker = HvfGUIStartWorker.run
    /// The screen the VM window opens on, the one with the window the user started it from.
    /// Windows reads the rate once, when its display driver starts.
    var screenRefreshRate: @MainActor () -> Int? = { NSScreen.main?.maximumFramesPerSecond }
    var mutationReservation: HvfRuntimeMutationReservation?
    /// Snapshot work outside a mutation reservation: verify, delete, or create while the VM runs.
    var unreservedSnapshotOperations = 0
    /// When `SUSPEND` was sent, until the probe says anything about it.
    var suspendSentAt: TimeInterval?
    /// False from a Windows restart, or the start of a suspended VM, until the new VM process reads input.ctl:
    /// a restart's process never sees what was written before that.
    var vmmListening = true
    /// Where the VMM's mouse was last put on the first display.
    var lastLegacyPlace = "0x0"
    var liveSaveReply: CheckedContinuation<String, Never>?
    var liveSaveWatch: Task<Void, Never>?
    var ownedStartNow: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    let workAdmissionGate = HvfRuntimeWorkAdmissionGate()
    /// Keyboard and mouse are basic (input.ctl only) until an agent restart or guest reset (HvfSessionInputDriver);
    /// the display says so (HvfDisplayNoticeStrips) until the user closes the notice, which clears this.
    @Published var inputStopped = false
    let sleepPreventionID = UUID()
    var sleepPrevention = ControlAppPower.shared
    func updateSleepPrevention() {
        sleepPrevention.update(sleepPreventionID, active: hasGuestTask, ramMiB: config.ramMiB, paused: pause == .paused)
    }
    /// Cleanup can remain unconfirmed after a dead runner, but no guest task is using the Mac.
    private var hasGuestTask: Bool {
        if runtimeStartupWorkerPending { return true }
        if let process { return process.isRunning }
        return hasRetainedAttachment && connectionState != .stopped
    }
    var process: Process?
    var ownedController: HvfOwnedRunController?
    @Published var forceStopTarget: HvfForceStopTarget?
    @Published var stopWait: HvfGuestStopWait? // what Windows is doing while a Stop waits for it
    @Published var restartRequest: HvfPendingRestart? { // a Restart or Reset sent this boot (HvfGuestRestart)
        didSet { if restartRequest != nil { camera.disconnect() } }
    }
    @Published var resetConfirmation: HvfResetConfirmation? // the Reset the user is asked to confirm
    @Published var restartNotice: String? // a Reset that no helper took
    @Published var guestBoot = 0 // bumps at every guest reset record and at every run start or end
    @Published var suspendMemoryPercent: Int?
    @Published var pause = HvfPauseState.running { // what the probe last said about Pause (HvfGuestPause)
        didSet {
            if oldValue == .suspending && pause != .suspending { suspendMemoryPercent = nil }
            if pause.holdsInput && !oldValue.holdsInput {
                displayPauseGeneration &+= 1
                camera.disconnect()
            }
            guestRunClock.hold(pause.holdsInput, host: hostNow())
            updateSleepPrevention()
            #if canImport(AppKit)
            if oldValue.holdsInput, !pause.holdsInput {
                fetchNextGuestFile()
                if oldValue == .suspending, serviceStarted { sendDropsWaitingForWindows() }
                frameSource.resumeDisplayLinks()
                if config.usesSecondDisplay { secondDisplay.frameSource.resumeDisplayLinks() }
            }
            #endif
        }
    }
    /// A pause and resume can be reported in one log poll, with no display tick between them.
    private(set) var displayPauseGeneration: UInt64 = 0
    /// The host clock behind guestNow(): uptime (ownedStartNow), which stops while the Mac sleeps, as the guest does. On
    /// the wall clock an input receipt still awaited at sleep expired on wake and stopped all input.
    lazy var hostNow: () -> Date = { [unowned self] in Date(timeIntervalSinceReferenceDate: self.ownedStartNow()) }
    var guestRunClock = HvfGuestRunClock()
    @Published var pauseNotice: String? // a Pause or Resume that did not happen, or a full drive's pause
    @Published var startRefusal: String? // why the last start was refused (HvfSuspend, HvfRollback)
    var diskFullPath: String? { // `BVSTORAGE full … path=` arrives before `BVPAUSE paused`
        didSet { if diskFullPath != nil && oldValue == nil { displayPauseGeneration &+= 1 } }
    }
    var runtimeTransitionInProgress = false
    var timer: Timer?
    private var runLog = HvfSessionRunLog()
    var observedResume = false
    var savedResumeResources: HvfSuspend.SavedResources?
    // The runner's child events and the log can arrive in either order across a restart.
    var helperLogGeneration: UInt64 = 0
    var deviceShape = HvfDeviceShape()
    var readingRunLogBacklog: Bool { runLog.readingBacklog }
    var lastHeartbeatDate: Date?
    var openSettingsSheets = Set<ObjectIdentifier>()
    var serviceStarted = false
    /// qemu-guest-agent answers in a Linux VM. Windows' agent has `serviceStarted`; its commands mean nothing here.
    var linuxAgentReady = false
    /// Linux suspended itself (`BVSLEEP`): a key or a click wakes it (HvfLinuxGuest).
    @Published var guestAsleep = false
    /// Control lines for settings changed while Windows runs (port forwards), by verb. Each Windows
    /// restart starts a new VM process with the settings of the start (hvf-runner), so they go again
    /// at each service start until the VM stops.
    var liveControlLines: [String: String] = [:]
    @Published var guestToolsID: String?
    var guestStartApps = false // the agent's last READY carried `startapps` (HvfGuestStartApps)
    weak var pinnedAppsWaiting: HvfGuestStartAppsController?
    var guestOpenShare = false
    var hardwareCursorOffSent = false // HWCursor=0 went to the guest after the setting was turned off
    // Windows links (HvfGuestLinks.swift): the registration's removal went to the guest after the setting was
    // turned off, the last link opened, and what opens it.
    var guestLinksOffSent = false
    var guestFilesOffSent = false
    var guestFilesGeneration = UUID() // turning off Open on Mac invalidates even a copy already moving to Downloads
    var guestFilesWaiting: [String] = [] // paths Windows asked the Mac to open (HvfGuestFiles)
    var guestFilesComing: Set<String> = [] // the places in it that files still coming have
    var guestFilesFolder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    var revealInFinder: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    var lastGuestLinkOpen: Date?
    /// Links the probe logged before this session existed are never opened: a reattached session reads run.log
    /// from its start, and a link younger than the freshness window would open a second time.
    let guestLinksNotBefore = Date()
    var guestLinkOpener: any HvfURLOpener = HvfWorkspaceURLOpener()
    let guestLinkNotice = HvfGuestLinkNotice()
    // Windows printing (HvfGuestPrint.swift): the printer's removal went to the guest after the setting was
    // turned off, the printer-failed notice was shown, the jobs waiting for a print panel, the one shown, and
    // what shows it.
    var printOffSent = false
    var printSetupFailureShown = false
    var printQueue: [HvfGuestPrint.Job] = []
    var printShowing: URL?
    var printPanelPresented = false
    var printGeneration = UUID()
    var printVerificationTask: Task<Void, Never>?
    var printVerifier: @Sendable (HvfGuestPrint.Job) -> Bool = HvfGuestPrint.verified
    var printPresenter: any HvfPrintPresenter = HvfPDFPrintPresenter()
    let printNotice = HvfGuestPrintNotice()
    // A guest report replaces the grow message but still describes the same disk capacity.
    var diskGrowNoticeBytes: UInt64?
    @Published var diskGrowNotice: String? {
        didSet { if diskGrowNotice == nil { diskGrowNoticeBytes = nil } }
    }
    @Published var diskExtendProblem: String? // that report when it needs the user: blocked, or failed for good
    var diskExtendInFlight = false
    @Published var dataDiskNotice: String? // a new data disk's drive letter, or one Windows started without (HvfDataDisks)
    var attachedDataDisks: [String: Int] = [:] // this run's data disks: path to NVMe namespace ID
    var dataDiskFormatInFlight = false
    @Published var dataDiskExport: HvfHelperProcess.CancelHandle?
    @Published var dataDiskTransferStatus: String?
    @Published var dataDiskImport: HvfHelperProcess.CancelHandle?
    @Published var disc: String? { // Reinserting the same ISO also invalidates the old drive letter.
        didSet {
            discInsertion += 1
            if discNotice != nil { discNotice = nil }
        }
    }
    private(set) var discInsertion = 0
    @Published var discNotice: String?
    @Published var dragOutNotice: String?
    /// The agent's last READY carried `dragout`; the drag asked for, and those whose files are coming (HvfDragOut).
    var guestDragOut = false
    /// The last `BVAGENT POINTER` of this agent: Windows shows a pointer, drawn by the display or by itself.
    var guestShowsPointer = false
    var dragOutAsked: (id: String, folder: URL, answer: (HvfDragOutOffer?) -> Void)?
    var dragOuts: [String: HvfDragOutOffer] = [:]
    var askedDiscs: Set<String> = [] // what the user asked for here in this run
    var chosenDisc: String? // the last of them that went in, for the next Windows restart
    var legacyPaste = HvfLegacyPasteState() // a pending clipboard paste and display input held behind it
    private(set) var keyboardDraft = HvfKeyboardDraft()
    weak var submittedKeyboardDraft: HvfTextDraftDelivery?
    var heldKeys = HvfHeldKeys() // Mac keys held down on the guest (HvfEngineSessionHeldKeys.swift)
    weak var gamepadOwner: FBLayerView?
    var gamepadReport = HvfGamepadReport()
    var guestCaretQuery: HvfGuestCaretQuery? // where the guest's text caret is, asked once per composition
    let inputDriver = HvfSessionInputDriver()
    @Published var mouseCaptured = false // HvfMouseCapture
    weak var mouseCaptureOwner: FBLayerView? // cleared immediately even when SwiftUI defers the published change
    var mouseLook = CGVector.zero // captured movement not yet sent to the guest
    var reportedKeyboard: String? // what Guest Tools said of Windows' keyboard since this session began
    var scrollAccumulator = HvfScrollAccumulator() // the scroll fraction not yet sent to the guest
    let appPacing = HvfAppPacingRecords() // the session's app-side display and input records
    var attachedToExistingProcess = false { didSet { attachedLivenessGeneration &+= 1 } }
    var nextAttachedLivenessCheck = Date.distantPast
    private var attachedLivenessGeneration: UInt64 = 0 // a late lookup answers for an earlier attachment
    private var attachedLivenessLookupInFlight = false
    let liveInputFile = HvfLiveInputFile()
    private var liveInputWriteFailureReported = false
    @Published var keepsGuestResolution = false {
        didSet { if !keepsGuestResolution { pendingResolution = nil } }
    }
    var pendingResolution: String?
    @Published var resolutionNotice: String?
    var displayResize = HvfDisplayResizeRequest() // the display window size the guest display should follow
    /// App Windows waiting for Guest Tools: after a Windows restart, or a VM window opened for a VM last left in App
    /// Windows (HvfDisplayWindowPlacement.appWindows). poll() enters it once Guest Tools runs; the run's end, Leave or
    /// the VM window going full screen drops it.
    @Published var appWindowsPending: HvfAppWindowsController?
    /// App Windows while it is on (HvfAppWindowsController). Its window lists follow run.log as it grows.
    @Published var appWindows: HvfAppWindowsController? {
        didSet {
            guard (appWindows == nil) != (runLogWatch == nil) else { return }
            runLogWatch?.cancel()
            runLogWatch = appWindows == nil ? nil : HvfRunLogWatch(path: config.runLogURL.path) { [weak self] in
                if let self, self.timer != nil { self.poll() }
            }
        }
    }
    private var runLogWatch: HvfRunLogWatch?
    var processLaunch: (Process) throws -> Void = { try $0.run() }
    let processIsRunning: (String) -> Bool
    var ownedProcessIdentity: HvfOwnedRuntimeIdentity?
    var lastOwnedExit: HvfOwnedRuntimeExit?
    let vtpmKeyProvider: VTPMStateKeyProviding

    init(
        config: HvfEngineConfig,
        repoRoot: URL = HvfEngineSession.defaultRepoRoot(),
        processIsRunning: @escaping (String) -> Bool = { Shell.isProcessRunning(matching: $0) },
        vtpmKeyProvider: VTPMStateKeyProviding = KeychainVTPMStateKeyStore()
    ) {
        self.config = config
        self.repoRoot = repoRoot
        self.processIsRunning = processIsRunning
        self.vtpmKeyProvider = vtpmKeyProvider
        // The 10 ms input pump waits out a pause: no receipt comes before the guest runs again.
        inputDriver.onPoll = { [weak self] in if self?.pause == .running { self?.poll() } }
        inputDriver.now = { [weak self] in
            self?.guestNow() ?? Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime)
        }
        inputDriver.onDiagnostic = { [weak self] in self?.append(.unknown($0)) }
        inputDriver.onLegacyReplay = { [weak self] in self?.resendOnLegacy($0) }
        inputDriver.onLegacyBarrier = { [weak self] in _ = self?.appendLiveInput($0) }
        inputDriver.onInputStoppedChange = { [weak self] in self?.inputStopped = $0 }
        appPacing.observe(inputDriver)
    }

    deinit {
        timer?.invalidate()
        liveInputFile.close()
        let id = sleepPreventionID, power = sleepPrevention
        Task { @MainActor in power.update(id, active: false) }
    }

    // The injected launcher must run the supplied Process or throw before spawning it.
    convenience init(config: HvfEngineConfig, repoRoot: URL,
                     processLaunch: @escaping (Process) throws -> Void,
                     processIsRunning: @escaping (String) -> Bool,
                     vtpmKeyProvider: VTPMStateKeyProviding) {
        self.init(config: config, repoRoot: repoRoot,
                  processIsRunning: processIsRunning, vtpmKeyProvider: vtpmKeyProvider)
        self.processLaunch = processLaunch
    }

    // MARK: - Observation

    func beginRunLogBacklog() {
        runLog.beginBacklog(at: config.runLogURL)
    }

    func deferServiceUntilCaughtUp() -> Bool { runLog.deferService(boot: guestBoot) }

    func startPolling() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        timer?.tolerance = 0.01 // lets macOS fire it with other wake-ups
        poll()
    }

    /// Menu tracking can keep the ordinary timer from observing a reboot. Consume one normal
    /// batch, and don't launch if the menu predates a reset or more log bytes were waiting.
    func catchUpForAppLaunch() -> Bool {
        let boot = guestBoot
        guard let end = TailOffsetReader.size(of: config.runLogURL) else { return false }
        poll()
        return guestBoot == boot && runLog.offset >= end
    }

    func poll() {
        defer { updateSleepPrevention() }
        if guiStartCleanupOnly { ownedController?.tick(); return }
        let lines = consumeRunLog()
        expireUnacknowledgedReset()
        expireUnansweredPause()
        if portForwardNotice.cableRequestedAt != nil { portForwardNotice.expireCableChange(at: ownedStartNow()) }
        if audioNotice.request != nil { audioNotice.expireChange(now: ownedStartNow()) }
        refreshAgentSilence()
        refreshLowSpace()
        if let lastHeartbeatDate { // uptime, so time the Mac slept does not count
            lastHeartbeatAge = hostNow().timeIntervalSince(lastHeartbeatDate).rounded(.down)
        }
        if let controller = ownedController {
            controller.tick()
            if controller.teardownConfirmed { return }
        }
        if attachedToExistingProcess, !attachedLivenessLookupInFlight,
           HvfAttachedLivenessSchedule.isDue(now: Date(), next: nextAttachedLivenessCheck) {
            nextAttachedLivenessCheck = HvfAttachedLivenessSchedule.next(after: Date())
            lookUpAttachedLiveness()
        }
        flushDisplayResize()
        if config.usesSecondDisplay { secondDisplay.poll() }
        HvfScreenPreviews.shared.poll(self)
        pollOrderedInput(lines: lines)
        sendDueGuestCaret()
    }

    /// App Windows and ordered input must see the same batch, not separate reads of a growing log.
    private func consumeRunLog() -> [String] {
        let lines = runLog.readLines(from: config.runLogURL)
        // A full disk can pause Windows during a paste. Keep its receipt and
        // held keys together until this batch has confirmed the resume.
        // An App Windows list in this batch may also move the paste to another window.
        let waitForTarget = legacyPaste.pending != nil && (appWindows != nil || pause.holdsInput
            || lines.contains { $0.hasPrefix("BVPAUSE ") })
        if !waitForTarget { finishLegacyPaste(lines: lines) }
        answerGuestCaret(lines: lines)
        for event in runLog.events(in: lines) { handle(event) }
        if runLog.takeService(boot: guestBoot) { agentServiceStarted() }
        appWindows?.consume(lines)
        if waitForTarget { finishLegacyPaste(lines: lines) }
        rememberGuestKeyboard(lines: lines)
        // AppKit takes the Dock menu all at once. Refresh pins from this boot's Start
        // menu as soon as Windows is ready, even if the menu bar hasn't been opened.
        if let apps = pinnedAppsWaiting, runLog.caughtUp {
            if apps.unavailableReason == nil {
                pinnedAppsWaiting = nil
                apps.loadIfStale()
            } else if apps.opening != nil,
                      !runsWindows || guestToolsMissing || (serviceStarted && !guestStartApps && agentUpdateNotice.text != nil) {
                // The session already explains why Windows or Guest Tools couldn't start.
                apps.cancelOpening()
            }
        }
        // Guest Tools from a boot in the attachment backlog is not the one running now.
        if let waiting = appWindowsPending, runLog.caughtUp, HvfAppWindowsController.canEnter(self) {
            appWindowsPending = nil
            waiting.enter()
        }
        if runLog.takeResume() { resumeAfterReattach() }
        return lines
    }

    /// An attached VM has no Process handle: the lookup reads the disk's writer lock and waits for pgrep
    /// (tens of ms), which hitched the VM window every second on the main actor. One runs at a time.
    private func lookUpAttachedLiveness() {
        attachedLivenessLookupInFlight = true
        let generation = attachedLivenessGeneration, disk = config.targetDiskPath, isRunning = processIsRunning
        Task.detached { [weak self] in
            let running = isRunning(disk)
            await self?.finishAttachedLivenessLookup(running: running, generation: generation)
        }
    }

    private func finishAttachedLivenessLookup(running: Bool, generation: UInt64) {
        attachedLivenessLookupInFlight = false
        guard !running, generation == attachedLivenessGeneration else { return }
        markStopped()
        updateSleepPrevention()
    }

    // MARK: - Run boundaries

    func markStopped() {
        guard !runtimeTransitionInProgress, !mayHaveOwnedWork else { return }
        runtimeTransitionInProgress = true
        resetPendingPrintJobs()
        liveControlLines = [:]
        appPacing.end(evidenceDir: config.evidenceDir)
        if let process, let identity = ownedProcessIdentity, !process.isRunning {
            lastOwnedExit = HvfOwnedRuntimeExit(identity: identity, process: process)
        }
        ownedProcessIdentity = nil
        resetObservedInput()
        // A quick refusal can end the run before the first poll. Only consume diagnostics here.
        runLog.drain(from: config.runLogURL) { event in
            diskSyncNotice.consume(event)
            if case .unknown(let line) = event {
                if line.hasPrefix("BVSUSPEND refused: ") || line.hasPrefix(HvfSuspend.savedShape) { suspendReported(line) }
                if line.hasPrefix("BVROLLBACK failed: ") { startRefusal = HvfRollback.failedText(line) }
                if line.hasPrefix("BVTPM failed") { startRefusal = guestText(HvfRuntimeStartOutcome.tpmFailed) }
            }
        }
        timer?.invalidate()
        timer = nil
        process = nil
        closeLiveInput()
        attachedToExistingProcess = false
        shareRootNotice.reset()
        lowSpaceNotice.reset()
        agentUpdateNotice.reset()
        fileDrops.reset()
        clipboardImageNotice.reset()
        if disc != nil { disc = nil }
        if forceStopTarget != nil { forceStopTarget = nil }
        if stopWait != nil { stopWait = nil }
        guestBootChanged()
        if config.usesSecondDisplay { secondDisplay.windowsStopped() }
        HvfScreenPreviews.shared.stopped(self)
        guiStartCleanupOnly = false
        connectionState = .stopped
        runtimeTransitionInProgress = false
        // vm.json may change again: a display driver installed during this run is saved now,
        // whether or not the VM's view is open (a guest shutdown, another VM selected).
        HvfDisplayDriverFlag.saveIfStopped(self)
        HvfHostSettingLiveSave.saveIfStopped(self)
        if config.rollback && !isSuspended { forgetTemporaryGuestSettings() }
        displayDriverRestartRequired = false
        if displayDriverRestartNote == Self.closeSettingsNote { displayDriverRestartNote = nil } // Windows is off now
    }

    func forgetTemporaryGuestSettings() {
        guestToolsSeenOnDiscardableDisk = false
        guestToolsRepairRemovedMarker = false
        forgetGuestDisableCommands()
    }

    private func forgetGuestDisableCommands() {
        hardwareCursorOffSent = false
        guestFilesOffSent = false
        guestLinksOffSent = false
        printOffSent = false
    }

    func resetObservedRuntimeState(clearEvents: Bool) {
        resetPendingPrintJobs()
        liveControlLines = [:]
        if !hasPendingGUIStart { guiStartOperation = nil }
        appPacing.begin()
        resetObservedInput()
        runLog = HvfSessionRunLog()
        observedResume = false
        helperLogGeneration = 0
        nestedUnavailable = false
        nestedNotice = nil
        vmmListening = !isSuspended
        deviceShape = HvfDeviceShape()
        displayDriverUnboundDismissed = false
        displayDriverUnbound = false
        guestToolsDriveAttached = false
        // Both GUI and standalone CLI restore clear the previous Windows disk’s service marker.
        // Reapply saved choices on the first SERVICE of the new run, not on each in-guest reboot.
        if !isLinuxGuest && !guestToolsSeen { forgetGuestDisableCommands() }
        shareRootNotice.reset(missingFolder: config.missingShareFolder())
        portForwardNotice.reset()
        audioNotice.reset()
        graphics3DStatus = .requested
        diskSyncNotice.reset()
        lowSpaceNotice.reset()
        dataDiskNotice = nil
        startRefusal = nil
        disc = nil
        dragOutNotice = nil
        chosenDisc = nil
        askedDiscs = []
        attachedDataDisks = [:]
        bootFailureNotice.reset()
        agentUpdateNotice.reset()
        fileDrops.reset()
        clipboardImageNotice.reset()
        // A new run sets the printer and links up again and reports afresh.
        printNotice.show(nil)
        printSetupFailureShown = false
        guestLinkNotice.show(nil)
        guestBootChanged()
        liveInputWriteFailureReported = false
        driveDisconnected = false
        displayResize.deviceRestarted() // a new run's display starts at its default size; an attached one is unknown
        displayShowedFrame = false
        if clearEvents { events = [] }
    }

    // MARK: - Bound VMM channel (input.ctl)

    /// A Stop is waiting for Windows to shut down while the VMM still runs, so Windows takes input.
    var stopWaitsForWindows: Bool {
        connectionState == .stopping && ownedController?.waitsForGuestShutdown == true
    }

    @discardableResult func appendLiveInput(_ line: String) -> Bool {
        !guiStartCleanupOnly && inputDriver.allowLegacyWrite(line, binding: inputBinding) { writeLiveInput(line) }
    }

    /// True while a running VM's VMM takes requests on this run's input channel.
    var vmmControlAvailable: Bool {
        switch connectionState {
        case .booting, .connected: break
        case .stopped, .stopping, .timedOut: return false
        }
        return vmmListening && !guiStartCleanupOnly && inputDriver.router.binding == inputBinding
    }

    /// `RESIZE` and `RESET` are requests to the VMM, not guest input: they bypass the ordered input
    /// stream (`allowLegacyWrite` would refuse them or reset that stream) and check only that this run's
    /// input channel is still the bound one.
    func appendVMMControl(_ line: String) -> Bool {
        vmmControlAvailable && writeLiveInput(line)
    }

    /// `RESUME`, which a Stop or Force Stop already under way still sends: only this run's input
    /// channel takes it.
    func appendRunControl(_ line: String, admit: (() throws -> Void)? = nil) -> Bool {
        !guiStartCleanupOnly && inputDriver.router.binding == inputBinding && writeLiveInput(line, admit: admit)
    }

    func writeLiveInput(_ line: String, admit: (() throws -> Void)? = nil) -> Bool {
        do {
            try liveInputFile.appendLine(line, in: config.evidenceDir, admit: admit)
            liveInputWriteFailureReported = false
            return true
        } catch {
            if !liveInputWriteFailureReported {
                append(.unknown("live input write failed: \(error.localizedDescription)"))
                liveInputWriteFailureReported = true
            }
            return false
        }
    }

    /// One press of the guest's ACPI power button, read by the VMM from the live input channel.
    func pressGuestPowerButton() -> Bool { writeLiveInput("POWERBUTTON") }

    func closeLiveInput() {
        gamepadOwner = nil
        gamepadReport = HvfGamepadReport()
        liveInputFile.close()
    }
}
