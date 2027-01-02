import AppKit
import SwiftUI

/// Suspend for one VM: input.ctl `SUSPEND` saves the running Windows to `metadata/suspend.state` in the VM's
/// folder and ends the VM process (the probe's suspend.rs); the next start continues it and removes the file.
/// The saved state fits only the disks, firmware settings and devices it was saved with, so a start after a
/// change is refused (`BVSUSPEND refused: …`) and work on the disk waits while it exists.
enum HvfSuspend {
    static let command = "SUSPEND"
    static let savingAdvice = "Keep the drive connected until saving finishes."
    static let resumeFirst = "The VM is suspended. Start it and shut it down, or choose Discard Suspended State in the VM’s menu, then try again."

    static func resumeFirst(discardChanges: Bool) -> String {
        discardChanges ? "The VM is suspended. Start it and copy important files outside the VM before shutdown discards changes to the system disk." : resumeFirst
    }

    static func discardWarning(for config: VMConfig) -> String {
        if config.rollbackEnabled == true {
            return "You’ll lose open work and any changes on the temporary system disk, including saved files. If you can resume, copy important files outside the VM first."
        }
        return HvfLinuxGuest.text("Work that wasn’t saved in Windows is lost. The next start is like one after a power loss.", linux: config.isLinux)
    }

    static func stateURL(bundlePath: String) -> URL {
        URL(fileURLWithPath: bundlePath).appendingPathComponent("metadata/suspend.state")
    }

    static func isSuspended(bundlePath: String) -> Bool {
        FileManager.default.fileExists(atPath: stateURL(bundlePath: bundlePath).path)
    }

    /// `BVSUSPEND failed: <reason>`: Windows runs on.
    static func failedNotice(_ reason: String, discardChanges: Bool = false) -> String {
        if reason.contains("nested virtualization") { return "Use Pause or shut down Linux and turn off nested virtualization to use Suspend." }
        if reason.contains("3D graphics") { return "Windows can’t be suspended with 3D graphics on. It is still running." }
        if reason.contains("Guest Tools drive") {
            if discardChanges {
                return "The Guest Tools drive prevents Suspend. Use Pause to keep this session open. Copy important files outside the VM before shutdown discards them. Then turn off Discard changes at shutdown and install Guest Tools on the permanent disk."
            }
            return "The Guest Tools drive is attached. Finish installing Guest Tools, then shut down Windows and start the VM again before suspending."
        }
        if reason.contains("No space left") { return "Windows couldn’t be suspended because the drive with this VM is full. It is still running." }
        return "Windows couldn’t be suspended and is still running."
    }

    static let savedShape = "BVSUSPEND shape saved: "

    /// The probe prints the saved machine before refusing a shape mismatch (suspend.rs).
    /// Keep only recovery details, not the device dump. A skipped ISO has no boot media slot.
    struct SavedResources {
        let changes: String?
        let withoutInstaller: Bool
    }

    static func savedResources(_ line: String, current: HvfEngineConfig) -> SavedResources? {
        guard let saved = HvfSavedHardware(shape: line.dropFirst(savedShape.count)) else { return nil }
        let changes = saved.differs(from: current) ? "The saved session used \(saved.description). " : nil
        return SavedResources(changes: changes, withoutInstaller: line.contains(" virtio_boot_media_present: false,"))
    }

    /// `BVSUSPEND refused: <reason>`: nothing ran, and the saved state is still there.
    /// The runtime skips missing media (changed settings) and counts a replaced installer ISO as a changed disk.
    static func refusedText(_ reason: String, files: [String] = [], installerISO: String? = nil, linux: Bool = false,
                            resources: SavedResources? = nil) -> String {
        var missing = reason.split(separator: "is missing: ", maxSplits: 1).dropFirst().first.map(String.init)
        let guest = linux ? "Linux" : "Windows"
        if reason.contains("settings changed") {
            let skipped = linux && resources?.withoutInstaller == true
            let expected = skipped ? files : [installerISO].compactMap(\.self) + files
            missing = missing ?? expected.first { !FileManager.default.isReadableFile(atPath: $0) }
            let media = missing.map { "Put the missing file back: \($0). " } ?? ""
            var details = (resources?.changes ?? "") + media
            if skipped, let installerISO, VMLibrary.isReadableRegularFile(installerISO) {
                details += "Linux was suspended without the installer ISO. "
                if resources?.changes == nil {
                    return details + "Keep all drives connected. Check that this file is your installer ISO: \(installerISO). "
                        + "If so, temporarily rename only that file in Finder and choose Resume. Restore its name after Linux shuts down."
                }
                details += "Renaming the ISO alone won’t let Linux resume. "
            }
            if missing == nil || resources?.changes != nil {
                return "\(guest) couldn’t continue because the VM’s settings changed. " + details
                    + "Hardware settings are locked while suspended. To start without saved memory, choose Discard Suspended State, then Start. You’ll lose unsaved work."
            }
        }
        let cause = if let missing { "because it was using a file that is missing: \(missing). Put that file back" }
            else if installerISO != nil, reason.contains("disk changed") { "because the VM’s disk or installer ISO changed while it was suspended. Put the original file back" }
            else if reason.contains("disk changed") || reason.contains("variables changed") { "because the VM’s disk changed while it was suspended. Undo that change" }
            else if reason.contains("TPM did not open") { "because its TPM didn’t open. Restart your Mac and try again" }
            else if reason.contains("another version") { "because another version of BridgeVM saved it. Use that version" }
            else if reason.contains("damaged suspended") { "because its saved session is damaged. Restore the whole VM from a backup" }
            else { "from its saved state. Try again" }
        // The cause can include a verbatim Mac path, not guest-specific wording.
        return "\(guest) couldn’t continue \(cause), or choose Discard Suspended State to start \(guest) as after a power loss."
    }
}

extension HvfEngineSession {
    var resumeFirstNotice: String { HvfSuspend.resumeFirst(discardChanges: config.rollback) }

    var isSuspended: Bool {
        libraryBundlePath.map(HvfSuspend.isSuspended(bundlePath:)) ?? false
    }

    private var libraryBundlePath: String? { config.libraryContext?.config.bundlePath }

    var suspendAvailable: Bool { suspendRefusal == nil }

    /// All memory handled still leaves the disk sync and publication of the saved state.
    var suspendLabel: String {
        guard let percent = suspendMemoryPercent else { return "Suspending…" }
        return percent == 100 ? "Finishing the save…" : "Saving VM memory (\(percent)%)"
    }

    private var suspendRefusal: String? {
        if usingNestedVirtualization { return HvfSuspend.failedNotice("nested virtualization") }
        if config.virtioGpu3d { return guestText(HvfSuspend.failedNotice("3D graphics")) }
        if guestToolsDriveAttached { return HvfSuspend.failedNotice("Guest Tools drive", discardChanges: config.rollback) }
        if let diskFullPath {
            let drive = HvfVMDrive.name(mountPoint: diskFullPath)
            return guestText(drive.map(Self.fullDriveNotice) ?? Self.diskFullNotice)
        }
        guard libraryBundlePath != nil, pauseAvailable, !preparingSnapshot, pause == .running || pause == .paused else {
            return "Only a running VM can be suspended."
        }
        return nil
    }

    /// Why Suspend can't go ahead, or the one warning about each file copy it would cut short (then nil for that copy).
    /// The warning is not part of `suspendAvailable`: Suspend stays offered and says why. Hidden, a quit would offer
    /// only Shut Down, which cuts the copy short too.
    func refusalOrWarningBeforeSuspend() -> String? {
        suspendRefusal ?? fileDrops.warningBeforeSuspend(paused: pause == .paused).map(guestText)
    }

    func requestSuspend(admit: (() throws -> Void)? = nil) -> HvfPauseOutcome {
        if let message = refusalOrWarningBeforeSuspend() { return .refused(message) }
        guard sendHoldingInput(HvfSuspend.command, admit: admit) else {
            return .refused("Couldn’t send the suspend request to the VM.")
        }
        pause = .suspending
        suspendSentAt = ownedStartNow()
        pauseNotice = nil
        append(.unknown("suspend requested"))
        return .requested
    }

    /// A `BVSUSPEND` line from run.log.
    func suspendReported(_ line: String) {
        let prefix = "BVSUSPEND memory="
        if line.hasPrefix(prefix) {
            // Workers can report out of order. Only the save result ends a suspend.
            if pause == .suspending, let field = line.dropFirst(prefix.count).split(whereSeparator: \.isWhitespace).first,
               let value = Int(field), (0...100).contains(value), value > (suspendMemoryPercent ?? -1) {
                suspendMemoryPercent = value
            }
            return
        }
        if line.hasPrefix(HvfSuspend.savedShape) {
            savedResumeResources = HvfSuspend.savedResources(line, current: config)
            return
        }
        suspendSentAt = nil // the probe has the request
        if line.hasPrefix("BVSUSPEND failed: ") {
            pause = .running
            pauseNotice = discSaveFailure(line) ?? HvfSuspend.failedNotice(line, discardChanges: config.rollback)
        } else if line.hasPrefix("BVSUSPEND refused: ") {
            startRefusal = HvfSuspend.refusedText(line, files: config.dataDisks,
                installerISO: isLinuxGuest ? config.installerISO : nil, linux: isLinuxGuest, resources: savedResumeResources)
            savedResumeResources = nil
        } else if line.hasPrefix("BVSUSPEND saving") {
            pause = .suspending // also for a request this app didn't send
        } else if line == "BVSUSPEND resumed" || line.hasPrefix("BVSUSPEND resumed ") {
            observedResume = true
            // A restored snapshot can predate the user's KVM choice. The next
            // fresh helper reports whether it could enable the feature.
            if isLinuxGuest && config.nestedVirtualization {
                nestedUnavailable = true
                nestedNotice = "Linux resumed without KVM. Shut down and start the VM to use nested virtualization."
            }
            // Windows' agent sets its clock; nothing in Linux does until its time sync next corrects it.
            if isLinuxGuest { pauseNotice = HvfLinuxGuest.clockNotice }
        }
    }
}

/// The library's Suspend item for a running VM, and Discard Suspended State for a suspended one.
@MainActor
struct HvfSuspendMenuItem: View {
    @ObservedObject var session: HvfEngineSession

    var body: some View {
        if session.suspendAvailable {
            Button("Suspend", systemImage: "moon.zzz") { HvfPauseControl<EmptyView>.tell(session.requestSuspend().message) }
                .accessibilityIdentifier("bridgevm.library.vm.suspend")
        }
    }
}

/// Shown with a refused resume: trying again fails the same way, and discarding was only in the library's menus.
struct HvfDiscardSuspendedStateButton: View {
    @ObservedObject var session: HvfEngineSession
    let library: LibraryModel
    let config: VMConfig

    var body: some View {
        if session.startRefusal != nil, library.canDiscardSuspendedState(config) {
            Button("Discard Suspended State…") { library.confirmDiscardSuspendedState(config) }
                .accessibilityIdentifier("bridgevm.runtime.discard-suspended")
        }
    }
}

extension LibraryModel {
    func canDiscardSuspendedState(_ config: VMConfig) -> Bool {
        config.engineKind == .hvfEngine && HvfSuspend.isSuspended(bundlePath: config.bundlePath) && busyReason(slug: config.slug) == nil
    }

    /// Why the saved state could not be discarded, or nil.
    func discardSuspendedState(_ config: VMConfig) -> String? {
        if let refusal = libraryActionRefusal(for: config) { return refusal }
        guard VMLibrary.isCurrentRegistration(config, rootURL: rootURL) else {
            return "This VM changed. Refresh the library and check the VM before discarding its saved state."
        }
        // Discard one file. A replacement folder, or metadata linked to another VM, is not ours to clear.
        let state = HvfSuspend.stateURL(bundlePath: config.bundlePath)
        let metadata = open(state.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        defer { if metadata >= 0 { close(metadata) } }
        guard metadata >= 0, unlinkat(metadata, state.lastPathComponent, 0) == 0 else {
            return "Couldn’t remove the suspended state. Check the VM’s metadata folder and its permissions, then try again."
        }
        // The warning said these changes are lost. Only the saved state still needed the copies, and Move and
        // Duplicate would take them along. What can’t be removed now goes at the next start.
        _ = HvfRollback.discardCopies(bundlePath: config.bundlePath)
        if let session = hvfRuntimeDetailSession(for: config) {
            session.startRefusal = nil
            if session.config.rollback { session.forgetTemporaryGuestSettings() }
            HvfDisplayDriverFlag.saveIfStopped(session)
        }
        objectWillChange.send()
        return nil
    }

    func confirmDiscardSuspendedState(_ config: VMConfig) {
        let alert = NSAlert()
        alert.messageText = "Discard the suspended state of “\(config.name)”?"
        alert.informativeText = HvfSuspend.discardWarning(for: config)
        alert.addButton(withTitle: "Discard").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        HvfPauseControl<EmptyView>.tell(discardSuspendedState(config))
    }
}
