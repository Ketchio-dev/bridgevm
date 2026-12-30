import SwiftUI

/// A library VM's runtime-view launch preferences (RAM and CPUs, clipboard sync, network, durable disk writes,
/// microphone, display resolution, Retina resolution, Command key, shared folder, port forwards, display driver, 3D graphics, Windows links) are saved in vm.json, so every start path (runtime view,
/// dashboard, native CLI, relaunch) uses them. The experimental non-library entry keeps
/// view-local options.
extension HvfEngineSession {
    typealias RegistrationPublish = (Data, URL) -> VMRegistrationCommitOutcome
    var persistsLibraryPreferences: Bool { config.libraryContext != nil }

    /// A running or busy VM keeps the launch it was admitted with; saving then would
    /// also orphan its ownership, so preferences change only while fully stopped.
    var libraryPreferencesEditable: Bool {
        !hasActiveRuntimeWork && !hasRetainedAttachment && !workAdmissionGate.isChecking
    }

    /// A suspended Windows continues only on the machine it was saved on (the VMM's suspend.rs): new CPUs, memory,
    /// disks, network, display device or firmware resolution would make its next start fail.
    var machineSettingsEditable: Bool { libraryPreferencesEditable && !isSuspended }

    /// When a Settings control can change: `saved` while stopped, `machine` also not while suspended, `live` also
    /// while Windows runs (HvfHostSettingLiveSave).
    enum SettingKind { case saved, machine, live }
    func canChange(_ kind: SettingKind) -> Bool {
        guard persistsLibraryPreferences else { return true }
        switch kind {
        case .saved: return libraryPreferencesEditable
        case .machine: return machineSettingsEditable
        case .live: return libraryPreferencesEditable || HvfHostSettingLiveSave.liveSlug(self) != nil
        }
    }

    nonisolated static let invalidVMName = "Enter a VM name with 1 to \(VMLibrary.maximumVMNameCharacters) characters and no control characters."

    func saveVMName(_ name: String, publish: RegistrationPublish) -> String? {
        guard let trimmed = VMLibrary.normalizedDisplayName(name) else { return Self.invalidVMName }
        return saveLibraryPreference("VM name", publish: publish) { saved in
            saved.name = trimmed
            saved.displayName = trimmed
        }
    }

    /// Returns nil once vm.json holds `change` (or already did), otherwise the refusal or warning.
    /// Only the keys `change` sets differ from the saved registration; nothing else is migrated.
    /// `machine`: the change waits while Windows is suspended (`machineSettingsEditable`).
    func saveLibraryPreference(_ setting: String, machine: Bool = false, publish: RegistrationPublish,
                               change: (inout VMConfig) -> Void) -> String? {
        guard let context = config.libraryContext else { return nil }
        let stopFirst = "Shut down Windows before changing this setting."
        guard libraryPreferencesEditable else { return settingsWait(stopFirst) }
        if machine, isSuspended { return resumeFirstNotice }
        var current = context.config
        current.id = context.config.slug
        var updated = current
        change(&updated)
        // A rename can change only the Unicode spelling, leaving VMConfig equal.
        guard updated != current || !updated.name.utf8.elementsEqual(current.name.utf8) else { return nil }
        guard let persisted = onConfigurationPersisted, workAdmission != nil else {
            return "The VM library is unavailable. Return to the library and try again."
        }
        if let refusal = workAdmissionGate.check(workAdmission, reportRefusal: false) { return refusal }
        guard libraryPreferencesEditable else { return settingsWait(stopFirst) }
        // As for clone and move, a VM process this app is not attached to still owns the disk.
        guard !diskProcessIsRunning(context) else {
            return "Another process is using this VM’s disk. Shut down the VM and try again."
        }
        // VMConfig equality alone would let a stale setting overwrite a spelling-only rename.
        guard let registered = try? NativeLibraryReader.readConfig(rootURL: context.rootURL, id: context.config.slug),
              registered.matchesSettings(current) else {
            return "This VM’s settings changed on disk. Press Command-K in the library window and choose Refresh Library, then try again."
        }
        switch VMLibrary.saveOutcome(updated, rootURL: context.rootURL, publish: publish) {
        case .notPublished:
            return "Couldn’t save “\(setting)”. The previous value is still in use."
        case .committed:
            persisted(context.config, updated)
            return nil
        case .publishedButUnsynced:
            // vm.json already holds the new value, so the app must show it too.
            persisted(context.config, updated)
            return "BridgeVM updated “\(setting)” but couldn’t confirm the write to disk. Reopen Settings to check the value."
        }
    }

    private func diskProcessIsRunning(_ context: HvfLibraryLaunchContext) -> Bool {
        var disks = [config.targetDiskPath]
        if let saved = HvfEngineConfig.libraryVM(context.config, rootURL: context.rootURL)?.targetDiskPath,
           saved != config.targetDiskPath { disks.append(saved) }
        return disks.contains { !$0.isEmpty && processIsRunning($0) }
    }
}

extension VMConfig {
    /// Copy the settings editable in the runtime view, including its library name.
    func keepingRuntimePreferences(of other: VMConfig) -> VMConfig {
        var copy = self
        copy.name = other.name
        copy.displayName = other.displayName
        copy.startWithBridgeVM = other.startWithBridgeVM
        copy.libraryScreenPreview = other.libraryScreenPreview
        copy.memMiB = other.memMiB
        copy.cpuCount = other.cpuCount
        copy.clipboardSyncEnabled = other.clipboardSyncEnabled
        copy.networkEnabled = other.networkEnabled
        copy.durableDiskWritesEnabled = other.durableDiskWritesEnabled
        copy.rollbackEnabled = other.rollbackEnabled
        copy.secondDisplayEnabled = other.secondDisplayEnabled
        copy.gamepadEnabled = other.gamepadEnabled
        copy.nestedVirtualizationEnabled = other.nestedVirtualizationEnabled
        copy.cameraEnabled = other.cameraEnabled
        copy.microphoneEnabled = other.microphoneEnabled
        copy.guestResolution = other.guestResolution
        copy.retinaResolution = other.retinaResolution
        copy.commandKeyMode = other.commandKeyMode
        copy.windowsKeyboard = other.windowsKeyboard
        copy.virtioDisplayDriverInstalled = other.virtioDisplayDriverInstalled
        copy.waitingDisplayDriver = other.waitingDisplayDriver
        copy.experimental3DAllowed = other.experimental3DAllowed
        copy.hardwareCursor = other.hardwareCursor
        copy.openGuestLinksOnMac = other.openGuestLinksOnMac
        copy.openGuestFilesOnMac = other.openGuestFilesOnMac
        copy.printToMac = other.printToMac
        copy.sharedFolderHostPath = other.sharedFolderHostPath
        copy.sharedFolderGuestPath = other.sharedFolderGuestPath
        copy.windowsCopyFolder = other.windowsCopyFolder
        copy.additionalWindowsFolders = other.additionalWindowsFolders
        copy.createSharedFolderOnStart = other.createSharedFolderOnStart
        copy.portForwards = other.portForwards
        copy.dataDisks = other.dataDisks
        copy.isoPath = other.isoPath
        return copy
    }
}

extension HvfEngineConfig {
    /// Takes only the preferences the save changed from `launch` (built from `saved`); every
    /// other accepted option, including unsaved view edits, is kept.
    func adoptingSavedPreferences(_ launch: HvfEngineConfig, previous: VMConfig, saved: VMConfig) -> HvfEngineConfig {
        var rebound = self
        rebound.libraryContext = launch.libraryContext
        if saved.memMiB != previous.memMiB { rebound.ramMiB = launch.ramMiB }
        if saved.cpuCount != previous.cpuCount { rebound.smpCpus = launch.smpCpus }
        if saved.clipboardSyncEnabled != previous.clipboardSyncEnabled { rebound.clipboardSync = launch.clipboardSync }
        if saved.networkEnabled != previous.networkEnabled { rebound.virtioNet = launch.virtioNet }
        if saved.durableDiskWritesEnabled != previous.durableDiskWritesEnabled { rebound.durableDiskWrites = launch.durableDiskWrites }
        if saved.rollbackEnabled != previous.rollbackEnabled { rebound.rollback = launch.rollback }
        if saved.secondDisplayEnabled != previous.secondDisplayEnabled { rebound.secondDisplay = launch.secondDisplay }
        if saved.gamepadEnabled != previous.gamepadEnabled { rebound.gamepadEnabled = launch.gamepadEnabled }
        if saved.nestedVirtualizationEnabled != previous.nestedVirtualizationEnabled {
            rebound.nestedVirtualization = launch.nestedVirtualization
        }
        if saved.cameraEnabled != previous.cameraEnabled { rebound.cameraEnabled = launch.cameraEnabled }
        if saved.microphoneEnabled != previous.microphoneEnabled { rebound.microphoneEnabled = launch.microphoneEnabled }
        if saved.guestResolution != previous.guestResolution { rebound.guestResolution = launch.guestResolution }
        if saved.retinaResolution != previous.retinaResolution { rebound.retinaResolution = launch.retinaResolution }
        if saved.commandKeyMode != previous.commandKeyMode { rebound.commandKeyMode = launch.commandKeyMode }
        if saved.portForwards != previous.portForwards { rebound.portForwards = launch.portForwards }
        if saved.dataDisks != previous.dataDisks { rebound.dataDisks = launch.dataDisks }
        if saved.isoPath != previous.isoPath { rebound.installerISO = launch.installerISO }
        if saved.virtioDisplayDriverInstalled != previous.virtioDisplayDriverInstalled
            || saved.experimental3DAllowed != previous.experimental3DAllowed {
            rebound.virtioGpu3d = launch.virtioGpu3d
            rebound.virtioGpu2d = launch.virtioGpu2d
        }
        if saved.windowsCopyFolder != previous.windowsCopyFolder
            || saved.sharedFolderHostPath != previous.sharedFolderHostPath
            || saved.sharedFolderGuestPath != previous.sharedFolderGuestPath {
            rebound.shareHostDir = launch.shareHostDir
            rebound.shareGuestDir = launch.shareGuestDir
            rebound.shareToWindowsOnly = launch.shareToWindowsOnly
        }
        return rebound
    }
}

extension View {
    /// One message with OK, such as why a setting was not saved.
    func settingAlert(_ title: String, _ message: Binding<String?>) -> some View {
        modifier(HvfSettingAlert(title: title, message: message))
    }
}

private struct HvfSettingAlert: ViewModifier {
    let title: String
    @Binding var message: String?
    @Environment(\.hvfLinuxGuest) private var linux

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: {
            Text(HvfLinuxGuest.text(message ?? "", linux: linux))
        }
    }
}
