import AppKit

extension HvfEngineSession {
    var canCopyFilesFromMac: Bool {
        guard !runtimeStartupWorkerPending, !pause.holdsInput, !guestAsleep, restartRequest == nil else { return false }
        if isLinuxGuest { return linuxAgentReady && connectionState != .stopped && connectionState != .stopping }
        guard case .connected = connectionState else { return false }
        return serviceStarted
    }

    /// Same queue and progress as a Finder drop, but never open the files or target a guest window.
    func copySelectedFiles(_ files: [URL], boot: Int) -> Task<Void, Never>? {
        guard boot == guestBoot, canCopyFilesFromMac else { return nil }
        return copyDroppedFiles(files)
    }
}

extension HvfDisplayWindowState {
    func chooseFilesToCopy() {
        guard session.canCopyFilesFromMac else { return }
        let boot = session.guestBoot
        let picker = NSOpenPanel()
        picker.title = "Copy Files to VM"
        picker.prompt = "Copy"
        picker.canChooseDirectories = true
        picker.canChooseFiles = true
        picker.allowsMultipleSelection = true
        picker.resolvesAliases = false
        let parent = session.secondDisplay.window?.isMainWindow == true ? session.secondDisplay.window : window
        let selected: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let self else { return }
            if session.copySelectedFiles(picker.urls, boot: boot) == nil {
                tell("The VM changed or is no longer ready. Check the VM and choose the files again.")
            }
        }
        if let parent, parent.isVisible, parent.attachedSheet == nil {
            picker.beginSheetModal(for: parent, completionHandler: selected)
        } else {
            // App Windows hides the VM display.
            picker.begin(completionHandler: selected)
        }
    }
}
