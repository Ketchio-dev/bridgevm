import AppKit

extension HvfOpenFiles {
    /// Finder has no front Windows display to identify the destination. Confirm the VM before starting
    /// it or copying any files. A user can close a VM or replace its registration while the question is up.
    static func chooseDestination(for files: [URL], running: [HvfEngineSession], library: LibraryModel,
                                  choose: (String, [String], Bool) -> Int?,
                                  present: (HvfEngineSession) -> Void, tell: (String) -> Void) async {
        guard !ControlDisplayClose.quitting else { return }
        let item = files.count == 1 ? "“\(files[0].lastPathComponent)”" : "\(files.count) items"
        let changed = "The selected VM changed. Open the files again to choose where to copy them."
        if !running.isEmpty {
            let boots = running.map(\.guestBoot)
            let names = running.map { session in
                session.config.libraryContext.map { "\($0.config.name) (\($0.config.slug))" } ?? session.displayTitle
            }
            guard let index = choose(item, names, false), !ControlDisplayClose.quitting else { return }
            let session = running[index]
            guard session.runsWindows, session.guestBoot == boots[index] else { return tell(changed) }
            present(session)
            await session.copyDroppedFiles(files, open: true)?.value
            return
        }

        let candidates = library.vms.filter {
            $0.engineKind == .hvfEngine && !$0.isLinux && $0.installPending != true && !library.shouldShowWindowsInstall(for: $0)
        }
        guard !candidates.isEmpty else { return tell(noWindowsText) }
        let names = candidates.map { "\($0.name) (\($0.slug))" }
        guard let index = choose(item, names, true), !ControlDisplayClose.quitting else { return }
        guard let session = await library.startWindowsToOpen(candidates[index], present: present, tell: tell) else { return }
        await session.copyDroppedFiles(files, open: true)?.value
    }

    static func ask(item: String, names: [String], start: Bool) -> Int? {
        let alert = NSAlert()
        alert.messageText = "Open \(item) in Windows?"
        let target = names.count == 1 ? "“\(names[0])”" : "the selected VM"
        alert.informativeText = (start ? "BridgeVM will start or resume \(target)." : "BridgeVM will use \(target).")
            + " The selection will be copied to the Windows desktop and opened there."
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 28))
        if names.count > 1 {
            picker.menu?.autoenablesItems = false
            for name in names { picker.menu?.addItem(withTitle: name, action: nil, keyEquivalent: "") }
            picker.selectItem(at: 0)
            alert.accessoryView = picker
        }
        alert.addButton(withTitle: start ? "Start and Open" : "Open")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let selected = names.count == 1 ? 0 : picker.indexOfSelectedItem
        return names.indices.contains(selected) ? selected : nil
    }
}

extension LibraryModel {
    /// Opening a file or a pin can start Windows. Give it only to the run this request started.
    func startWindowsToOpen(_ config: VMConfig, present: (HvfEngineSession) -> Void,
                            tell: (String) -> Void) async -> HvfEngineSession? {
        guard !ControlDisplayClose.quitting else { return nil }
        guard vms.contains(config), !config.isLinux, !shouldShowWindowsInstall(for: config),
              VMLibrary.isCurrentRegistration(config, rootURL: rootURL),
              let session = hvfRuntimeDetailSession(for: config) else {
            tell("The selected VM changed. Choose it again in the library.")
            return nil
        }
        switch session.requestGUIStart(configuration: session.config, policy: .requireNew) {
        case let .refused(reason):
            tell(session.guestText(reason))
            return nil
        case let .accepted(ticket):
            present(session)
            while ticket.workerPending {
                try? await Task.sleep(for: .milliseconds(50))
                if Task.isCancelled || ControlDisplayClose.quitting { return nil }
            }
            guard case let .ownedLaunchAccepted(identity) = ticket.outcome,
                  session.ownedProcessIdentity == identity, session.runsWindows else {
                tell(session.guiStartFailureText ?? "Windows didn’t start. Try starting it from the library.")
                return nil
            }
            return session
        }
    }
}
