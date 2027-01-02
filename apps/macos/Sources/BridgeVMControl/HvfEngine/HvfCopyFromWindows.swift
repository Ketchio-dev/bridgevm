import AppKit

extension HvfDisplayWindowState {
    func askForWindowsFile() {
        guard session.canCopyFromWindows else { return }
        let boot = session.guestBoot
        let alert = NSAlert()
        alert.messageText = "Copy File from Windows"
        alert.informativeText = "Enter the full path to one file. In File Explorer, select the file and choose Copy as path. The copy goes to Downloads on your Mac without opening."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.placeholderString = #"C:\Users\Alex\Documents\Report.pdf"#
        field.setAccessibilityLabel("Windows file path")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Copy")
        alert.addButton(withTitle: "Cancel")
        present(alert) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            if let reason = session.copyFromWindows(field.stringValue, boot: boot) { tell(reason) }
        }
    }
}

extension HvfEngineSession {
    var canCopyFromWindows: Bool { !isLinuxGuest && guestDragOut && canCopyFilesFromMac }

    /// A user request, independent of the guest-initiated Open on Mac setting. Never launch the copy.
    func copyFromWindows(_ input: String, boot: Int) -> String? {
        var path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("\""), path.hasSuffix("\"") { path = String(path.dropFirst().dropLast()) }
        guard HvfGuestFiles.isFilePath(path), !path.hasSuffix("\\"), path.utf8.count <= 2048 else {
            return #"Enter one full Windows file path, such as C:\Users\Alex\Documents\Report.pdf."#
        }
        guard guestBoot == boot, canCopyFromWindows, catchUpForAppLaunch(), canCopyFromWindows else {
            return "Windows changed or is no longer ready. Check the VM and choose the file again."
        }
        guard dragOutAsked == nil, guestFilesComing.isEmpty else {
            return "Wait for the other file request to finish, then try again."
        }
        let progress = "Copying a file from Windows to Downloads…"
        let interrupted = "Windows stopped or restarted before the file reached your Mac. When Windows is ready, copy it again."
        dragOutNotice = progress
        // Said even after its progress was closed or replaced, but not once Windows stopped or restarted
        // (abandonDragOuts clears guestDragOut before it ends what was coming).
        let report = { [weak self] (result: String) in
            guard let self, guestDragOut || dragOutNotice == progress else { return }
            dragOutNotice = result
        }
        askDragOut(path: path) { [weak self] offer in
            guard let self else { return }
            guard let offer, offer.items.count == 1, let item = offer.items.first, !item.isFolder else {
                if let offer { cancelDragOut(offer) }
                report(guestDragOut ? "Windows couldn’t send that file. Check its path and try again." : interrupted)
                return
            }
            let output = HvfGuestFiles.freeURL(item.name, in: guestFilesFolder, taken: guestFilesComing)
            guestFilesComing.insert(output.path)
            offer.deliver(item, to: output) { [weak self] error in
                guard let self else { return }
                guestFilesComing.remove(output.path)
                guard guestBoot == boot || dragOutNotice == progress else { return }
                // HvfDragOut.Failed: it never came, so Downloads is not to blame. A reason Windows gave replaces this.
                report(error == nil ? "Copied “\(output.lastPathComponent)” to Downloads on your Mac."
                    : error is HvfDragOut.Failed ? interrupted
                    : "Couldn’t save the file in Downloads. Check the folder and free space on your Mac, then try again.")
            }
        }
        return nil
    }
}
