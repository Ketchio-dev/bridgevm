import Foundation
import Combine

@MainActor
final class HvfWindowsInstallSession: ObservableObject, ControlAppTerminationSession {
    @Published var stage: HvfWindowsInstallStage = .idle {
        didSet { if stage != oldValue { onStageChange?() } }
    }
    var onStageChange: (() -> Void)?
    @Published private(set) var logLines: [String] = []
    @Published private(set) var sourceActivity: String?
    @Published private(set) var startedAt: Date?

    /// These inputs are sealed into the VM: a new VM takes others, or `drivers` this VM's ISO again.
    enum Replacement { case installer, drivers }
    private(set) var replacement: Replacement?

    /// Whether trying again can't end differently. The CLI has only the failure's sentence.
    nonisolated static func retryIsUseless(_ failure: String) -> Bool {
        failure.hasPrefix(unusableDriversPrefix) || failure == HvfWindowsInstallPlan.invalidDiskSize
    }
    private nonisolated static let unusableDriversPrefix = "The driver files for this VM can’t be used"

    /// The VM's driver files failed stage-hvf-windows-guest-payload.sh (`BLOCKER[guest-payload-<code>]:
    /// <why>`); they are sealed into the VM like the ISO. Codes about BridgeVM's own tools are not the user's.
    nonisolated static func unusableDrivers(_ lines: [String]) -> String? {
        let own = ["guest-payload-signature-tool", "guest-payload-output", "guest-payload-staging"]
        guard let line = lines.first(where: { line in
            line.contains("BLOCKER[guest-payload-") && !own.contains { line.contains("BLOCKER[\($0)]") }
        }) else { return nil }
        let why = line.components(separatedBy: "]: ").dropFirst().joined(separator: "]: ")
            .trimmingCharacters(in: .whitespaces).prefix(160)
        return unusableDriversPrefix + (why.isEmpty ? "" : " (\(why))")
            + ". Create a new VM and let BridgeVM download the drivers."
    }

    nonisolated static let editionMismatch =
        "BridgeVM couldn’t confirm the selected Windows edition. Restore the original ISO and choose Try Again, or create a new VM to choose another edition."
    nonisolated static let notArm64ISO =
        "This ISO isn’t Windows 11 for Arm. Restore the original Arm ISO and choose Try Again, or create a new VM with a Windows 11 Arm ISO from Microsoft."
    /// The screen shows a sentence, not the log's path (WindowsFileFailureFeedback): Try Again deletes
    /// that log, and its path stays in the log lines below the progress.
    nonisolated static let setupDidNotFinish = "Windows Setup stopped before it finished. Choose Try Again to start Setup over. If it stops again, the log shows where."
    nonisolated static let setupFilesFailed = "BridgeVM couldn’t prepare the setup files from the Windows ISO. Choose Try Again. If it fails again, download the ISO again and create a new VM with it."

    let plan: HvfWindowsInstallPlan
    var workAdmission: LibraryWorkAdmission?
    /// Called when the completed config is visible, even if its sync failed.
    var onCompleted: (() -> Void)?
    let execution: HvfWindowsInstallExecution
    typealias Validator = @Sendable (HvfWindowsInstallPlan) -> String?
    let validate: Validator
    let schedule: (@escaping @MainActor () async -> Void) -> Void
    var continuationAdmission: (@MainActor () -> String?)?
    var admissionPending = false
    private(set) var admittedBundle: NativeRuntimeFileIdentity?
    /// An attempt runs for about half an hour, mostly unattended: like a running VM it keeps the Mac
    /// from idle sleep (the "Keep Mac awake" setting), which would freeze the build or Windows setup.
    var attemptActive = false { didSet { updatePower() } }
    /// While the install VM runs (stage c), its memory counts in the Mac's shared-memory notice, so a VM
    /// running beside the install says when the two use more than the Mac can spare.
    private var installVMRunning = false { didSet { updatePower() } }
    let id = UUID()
    var sleepPrevention = ControlAppPower.shared
    var cancelled = false
    var commitStarted = false
    /// The Mac disk filled: the setup-file build fails, or the install VM pauses and nothing would resume
    /// it before the install's 25-minute watchdog. Either failure then says so.
    var diskFull = false
    nonisolated static let diskFullMessage =
        "The installation stopped because a drive is full. Free about 20 GB on the drive that holds this VM and on your Mac’s own disk, then choose Try Again."

    init(
        plan: HvfWindowsInstallPlan,
        validate: @escaping Validator = { $0.validationError() },
        schedule: @escaping (@escaping @MainActor () async -> Void) -> Void = { work in Task { await work() } },
        execution: HvfWindowsInstallExecution? = nil
    ) {
        self.plan = plan
        self.validate = validate
        self.schedule = schedule
        self.execution = execution ?? HvfWindowsInstallExecution()
    }

    // The reservation is committed before Published callbacks and survives every await.
    var isRunning: Bool { attemptActive }
    var canCancel: Bool { isRunning && !cancelled && !commitStarted }
    var blocksAppTermination: Bool { admissionPending || isRunning }
    var isInstallation: Bool { true }
    var requiresTerminationWait: Bool { isRunning && commitStarted }
    func requestTerminationStop() { if canCancel { cancel() } }
    func requestTerminationForceStop() { requestTerminationStop() }
    func pollTerminationWait() {}

    func cancel() {
        guard isRunning, !cancelled else { return }
        cancelled = true
        if commitStarted {
            appendLog("Finishing the installation. Your files will stay in place until it completes.")
            return
        }
        stage = .cancelling
        execution.process.cancel()
        appendLog("Installation canceled by user.")
    }

    func finish(_ terminal: HvfWindowsInstallStage) {
        stage = terminal
        attemptActive = false
    }

    func failUnlessCancelled(_ message: String, replacing input: Replacement? = nil) {
        guard !acknowledgeCancellation(cleanup: true) else { return }
        HvfWindowsInstallStaging.discardMedia(plan, admittedBundle: admittedBundle)
        replacement = diskFull ? nil : input
        finish(.failed(diskFull ? Self.diskFullMessage : message))
    }

    func acknowledgeCancellation(cleanup: Bool = false) -> Bool {
        guard cancelled, !commitStarted else { return false }
        if cleanup { HvfWindowsInstallStaging.discardMedia(plan, admittedBundle: admittedBundle) }
        finish(.cancelled)
        return true
    }

    private func updatePower() {
        sleepPrevention.update(id, active: attemptActive,
                               ramMiB: installVMRunning ? HvfWindowsInstallPlan.installVMMemoryMiB : nil)
    }

    func runProcess(arguments: [String], extraEnvironment: [String: String], progressLog: URL?) async -> Bool {
        guard !cancelled else { return false }
        return await execution.process.run(plan: plan, arguments: arguments, environment: extraEnvironment,
            progressLog: progressLog, output: { [weak self] in self?.appendLog($0) })
    }

    func appendLog(_ line: String) {
        if stage == .preparingSource, let activity = HvfWindowsInstallStage.sourceActivity(for: line) {
            sourceActivity = activity
        }
        logLines.append(line)
        if logLines.count > 400 { logLines.removeFirst(logLines.count - 400) }
        if !diskFull, !commitStarted, line.hasPrefix("BVSTORAGE full") || line.contains("No space left on device") {
            diskFull = true
            if line.hasPrefix("BVSTORAGE full") { execution.process.cancel() } // end the paused VM now
        }
    }
}

extension HvfWindowsInstallSession {
    /// Acknowledges validation and pipeline scheduling, not completion.
    /// Use cancel(); cancelling this task handle does not cancel the installation.
    @discardableResult
    func start() -> Task<Void, Never>? {
        guard !admissionPending, !isRunning, stage != .done else { return nil }
        // Existing library admission must not see its own attempt as a conflict.
        admissionPending = true
        defer { admissionPending = false }
        guard workAdmission?(true) == nil else { return nil }
        admittedBundle = NativeRuntimeFileIdentity(directoryAt: plan.bundlePath)
        attemptActive = true
        cancelled = false
        commitStarted = false
        diskFull = false
        execution.process.reset()
        startedAt = Date()
        logLines = []
        sourceActivity = nil
        replacement = nil
        stage = .validating
        return Task { await validateAndSchedule() }
    }

    private func validateAndSchedule() async {
        guard !acknowledgeCancellation() else { return }
        if plan.files.isInterrupted {
            stage = .recovering
            schedule {
                guard !self.acknowledgeCancellation() else { return }
                self.appendLog("Recovering the previous Windows installation.")
                await self.save(as: .recovering)
            }
            return
        }
        guard plan.targetDiskBytes != nil else {
            replacement = .installer
            finish(.failed(HvfWindowsInstallPlan.invalidDiskSize))
            return
        }
        let error = await Task.detached(priority: .userInitiated) { [plan, validate] in validate(plan) }.value
        guard !acknowledgeCancellation() else { return }
        if let error {
            replacement = error.hasPrefix(HvfWindowsInstallPlan.isoUnreadable) ? .installer : nil
            finish(.failed(error))
            return
        }
        stage = .preparingSource
        schedule { await self.run() }
    }

    /// Each step reopens paths after a potentially long wait. A restored copy of
    /// the bundle can have the same registration and request as the one we started.
    private func stillInstallingOriginal() -> Bool {
        guard let admittedBundle, admittedBundle == NativeRuntimeFileIdentity(directoryAt: plan.bundlePath) else {
            finish(.failed("The VM folder changed during setup. Reconnect its drive or put the original VM folder back, then refresh the library."))
            return false
        }
        return true
    }

    private func run() async {
        guard !acknowledgeCancellation(), stillInstallingOriginal() else { return }
        do {
            try await execution.prepareMedia(plan)
        } catch {
            appendLog(WindowsFileFailureFeedback.diagnostic("preparation", error))
            if WindowsFileFailureFeedback.isOutOfSpace(error) { diskFull = true }
            failUnlessCancelled(WindowsFileFailureFeedback.preparation)
            return
        }
        guard !acknowledgeCancellation(cleanup: true), stillInstallingOriginal() else { return }
        let build = plan.sourceBuildCommand()
        guard await runProcess(arguments: build.arguments, extraEnvironment: build.environment, progressLog: nil) else {
            if logLines.contains(where: { $0.hasPrefix("FAIL: ISO not found:") }) {
                failUnlessCancelled(plan.missingISOMessage, replacing: .installer)
            } else if logLines.contains("FAIL: windows-edition-mismatch") {
                failUnlessCancelled(Self.editionMismatch, replacing: .installer)
            } else if logLines.contains(where: { $0.contains("FAIL: not-arm64-iso") }) {
                failUnlessCancelled(Self.notArm64ISO, replacing: .installer)
            } else if !cancelled, logLines.contains("[build-src] attaching ISO"),
                      !logLines.contains(where: { $0.hasPrefix("[build-src] ISO mounted at ") }),
                      await Task.detached(priority: .utility, operation: { [plan] in
                          HvfWindowsInstallISOCheck.mountsOfOpenImage(plan.request.isoPath) != nil
                      }).value {
                failUnlessCancelled("The Windows ISO is already open. Eject it in Finder, or restart your Mac if it isn’t listed, then choose Try Again.")
            } else if logLines.contains(where: {
                $0.hasPrefix("BLOCKER[guest-tools-missing]:") || $0.hasPrefix("BLOCKER[guest-payload-signature-tool]:")
            }) {
                failUnlessCancelled(WindowsFileFailureFeedback.reinstall)
            } else if let message = Self.unusableDrivers(logLines) {
                failUnlessCancelled(message, replacing: .drivers)
            } else {
                failUnlessCancelled(Self.setupFilesFailed, replacing: .installer)
            }
            return
        }
        guard !acknowledgeCancellation(cleanup: true), stillInstallingOriginal() else { return }

        stage = .installing
        if let refusal = continuationAdmission?() {
            failUnlessCancelled(refusal)
            return
        }
        let installLog = URL(fileURLWithPath: plan.stagingEvidenceDir).appendingPathComponent("run.log")
        installVMRunning = true
        let installed = await runProcess(arguments: plan.installCommand(), extraEnvironment: [:], progressLog: installLog)
        installVMRunning = false
        guard installed else {
            appendLog("Windows Setup log: \(installLog.path)")
            failUnlessCancelled(Self.setupDidNotFinish)
            return
        }
        guard !acknowledgeCancellation(cleanup: true) else { return }
        await save(as: .finalizing)
    }

    /// The save has no rollback: from here a cancellation waits for it.
    private func save(as saving: HvfWindowsInstallStage) async {
        guard stillInstallingOriginal() else { return }
        commitStarted = true
        stage = saving
        do {
            try await execution.finalize(plan)
        } catch let published as HvfWindowsInstallFinalization.PublishedButUnconfirmed {
            appendLog(WindowsFileFailureFeedback.diagnostic("\(saving)", published.cause))
            finish(.failed(HvfWindowsInstallFinalization.PublishedButUnconfirmed.message))
            onCompleted?()
            return
        } catch {
            appendLog(WindowsFileFailureFeedback.diagnostic("\(saving)", error))
            // Try Again skips Setup only after the staged pair has its recovery marker.
            let failure = saving == .recovering ? WindowsFileFailureFeedback.recovery
                : plan.files.isInterrupted ? WindowsFileFailureFeedback.finalization : WindowsFileFailureFeedback.setupMustRestart
            finish(.failed(failure))
            return
        }
        appendLog("Verified and seeded the UEFI boot entry and Microsoft-only Secure Boot keys.")
        appendLog("Windows installation complete.")
        finish(.done)
        onCompleted?()
    }
}
