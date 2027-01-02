import Foundation

extension HvfEngineSession {
    private var linuxDropRefusal: String? {
        if guestAsleep { return "The files weren’t copied because Linux was asleep. Drop them again when it’s awake." }
        return linuxAgentReady ? nil : HvfLinuxFileDrop.noAgent
    }

    private var dropsFolder: URL {
        URL(fileURLWithPath: (config.ctlFilePath as NSString).deletingLastPathComponent)
            .appendingPathComponent("drops", isDirectory: true)
    }

    /// For the start of a new run: copies in either direction that a crash cut short. A run the app only attached
    /// to may still be reading its own.
    func clearLeftoverCopies() {
        guard !attachedToExistingProcess else { return }
        HvfFileDropQueue.discard(dropsFolder, root: dropsFolder)
        HvfFileDropQueue.sweep(beside: dropsFolder)
        HvfDragOutOffer.cleanUp(in: HvfDragOut.root(ctlFilePath: config.ctlFilePath))
    }

    /// Dragging a project folder must not also send the VMs stored inside it.
    private var vmDropExclusions: [String] {
        var paths = [String]()
        if let library {
            paths.append(library.rootURL.path)
            for vm in library.vms {
                paths.append(library.rootURL.appendingPathComponent(vm.slug).path)
                paths.append(vm.bundlePath)
            }
        } else if let context = config.libraryContext {
            paths = [context.rootURL.path, context.rootURL.appendingPathComponent(context.config.slug).path, context.config.bundlePath]
        }
        return paths
    }

    /// A Finder drop onto the display: stage the items next to the control file, then hand the
    /// folder to the runtime, which copies it to the guest user's Desktop (file_drop.rs); with
    /// `open` (Finder's Open With, a drop on the Dock icon, HvfOpenFiles) it then opens each item
    /// there with its default Windows app; `at` (a drop on the display) then drops them on the window at
    /// that point, as a drag from Explorer would. While Windows is still starting, the staged items wait for
    /// the agent's SERVICE start, or end once Guest Tools are known to be missing. Returns the staging work so tests can wait for it.
    @discardableResult
    func copyDroppedFiles(_ items: [URL], open: Bool = false, at: HvfGuestPixel? = nil) -> Task<Void, Never>? {
        guard !items.isEmpty else { return nil }
        switch connectionState {
        case .booting, .connected, .timedOut: break
        case .stopped, .stopping:
            fileDrops.refuse(guestText(HvfFileDropQueue.notRunningText))
            return nil
        }
        let linux = isLinuxGuest
        let itemName = items.count == 1 ? items[0].lastPathComponent : nil
        if pause == .suspending { fileDrops.refuse(guestText(HvfFileDropQueue.suspendingText), itemName: itemName); return nil }
        if linux, let linuxDropRefusal { fileDrops.refuse(linuxDropRefusal, itemName: itemName); return nil }
        if guestToolsMissing { fileDrops.refuse(HvfFileDropQueue.noGuestToolsText, itemName: itemName); return nil }
        fileDrops.linux = linux
        let root = dropsFolder, available = freeSpace, vmFolders = vmDropExclusions
        let (id, staging) = fileDrops.begin(in: root, open: open, itemName: itemName, at: at)
        return Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                Result(catching: {
                    let free = available(root.deletingLastPathComponent())
                    guard linux else { return try HvfFileDropStaging.stage(items, into: staging, free: free, vmFolders: vmFolders) }
                    let files = staging.appendingPathComponent("files")
                    let summary = try HvfFileDropStaging.stage(items, into: files, linux: true, free: free, vmFolders: vmFolders)
                    if summary.bytes <= HvfLinuxFileDrop.maxBytes {
                        try HvfLinuxFileDrop.pack(files, to: staging.appendingPathComponent("files.tar"))
                    }
                    return summary
                })
            }.value
            self?.finishStaging(id: id, staging: staging, open: open, at: at, outcome: outcome)
        }
    }

    private func finishStaging(id: String, staging: URL, open: Bool, at: HvfGuestPixel?,
                               outcome: Result<HvfFileDropStaging.Summary, Error>) {
        // The VM stopped while this drop was staging: never hand it to a later run.
        guard fileDrops.isPending(id) else {
            HvfFileDropQueue.discard(staging)
            return
        }
        switch outcome {
        case let .failure(error):
            append(.unknown("file drop \(id) staging failed: \(error.localizedDescription)"))
            if let full = error as? HvfFileDropStaging.NotEnoughSpace { return fileDrops.stagingFailed(id, full.localizedDescription) }
            fileDrops.stagingFailed(id)
        case let .success(summary):
            // A clone is instant and takes no space; a plain copy (another volume) reads every byte.
            append(.unknown("file drop \(id) staged: files=\(summary.files) folders=\(summary.folders) "
                + "bytes=\(summary.bytes) cloned=\(summary.cloned) copied=\(summary.copied) skipped=\(summary.skipped) unreadable=\(summary.unreadable)"))
            guard summary.files + summary.folders > 0 else { return fileDrops.nothingToCopy(id, summary: summary) }
            if isLinuxGuest {
                if let linuxDropRefusal { return fileDrops.stagingFailed(id, linuxDropRefusal) }
                guard summary.bytes <= HvfLinuxFileDrop.maxBytes else { return fileDrops.stagingFailed(id, HvfLinuxFileDrop.tooLarge) }
                return fileDrops.staged(id, summary, sent: sendLinuxDrop(id, tar: staging.appendingPathComponent("files.tar")))
            }
            // The runtime reads the control file only once the agent's service started.
            guard pause != .suspending, serviceStarted, case .connected = connectionState else {
                return fileDrops.waitForWindows(id, summary)
            }
            fileDrops.staged(id, summary, sent: sendDrop(id, staging: staging, open: open, at: at))
        }
    }

    /// At the agent's SERVICE start: the drops staged while Windows was starting go now, in drop order.
    func sendDropsWaitingForWindows() {
        // A late SERVICE start must not begin a partial copy while saving the VM.
        guard pause != .suspending else { return }
        for job in fileDrops.waitingForWindows() {
            let sent = sendDrop(job.id, staging: job.staging, open: job.open, at: job.at)
            fileDrops.staged(job.id, job.summary, sent: sent)
        }
    }

    private func sendDrop(_ id: String, staging: URL, open: Bool, at: HvfGuestPixel?) -> Bool {
        sendCtl("BVDROP \(id) \(Data(staging.path.utf8).base64EncodedString())" + (open ? " open" : "")
            + (at.map { " at=\($0.x),\($0.y)" } ?? ""))
    }
}
