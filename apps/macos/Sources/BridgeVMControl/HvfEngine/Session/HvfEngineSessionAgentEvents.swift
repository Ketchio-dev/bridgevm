import Foundation
import BridgeVMWindowProtocol

extension HvfEngineSession {
    private static let pointerPrefix = "BVAGENT POINTER "

    func append(_ event: BvAgentEvent) {
        shareRootNotice.consume(event)
        diskSyncNotice.consume(event)
        bootFailureNotice.consume(event, linux: isLinuxGuest, installer: config.installerISO != nil)
        agentUpdateNotice.consume(event, temporary: discardsChangesAtShutdown)
        fileDrops.consume(event)
        clipboardImageNotice.consume(event)
        agentSilenceNotice.consume(event)
        // Measured live: with App Windows' lines in it, a dragged window's moves re-rendered every view of this VM (the
        // library, its menus) dozens of times a second and pushed Guest Tools' messages out of the feed.
        if appWindows?.isActive == true, case let .unknown(line) = event, GuestWindowWire.isTraffic(line) { return }
        if case let .unknown(line) = event, line.hasPrefix(Self.pointerPrefix) { return }
        if case let .commandOutput(label, _) = event, label.hasPrefix(HvfAppWindows.iconVerb) { return } // a picture
        events.append(HvfGuestLinks.feedEvent(event))
        if events.count > 500 { events.removeFirst(events.count - 500) }
    }

    /// What the agent takes, from its READY line.
    private func agentAdvertised(_ ready: String) {
        // Match the ID the updater reads, not the hostname or the update target.
        let token = ready.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("agent=") }
        guestToolsID = token?.dropFirst(6).wholeMatch(of: #/[0-9a-f]{16}/#).map { String($0.output) }
        guestStartApps = HvfGuestStartApps.advertised(ready)
        guestOpenShare = ready.split(whereSeparator: \.isWhitespace).dropFirst().contains("openshare")
        guestDragOut = HvfDragOut.advertised(ready)
        guestSecondDisplay = HvfSecondDisplay.advertised(ready)
    }

    func agentServiceStarted() {
        serviceStarted = true
        // An already-running guest agent can answer the initial probe with
        // PONG instead of READY. The resident service still proves the link
        // is usable; otherwise ordered input never starts on that boot.
        if (connectionState == .booting || connectionState == .timedOut), ownedController?.failure == nil {
            connectionState = .connected(host: "BRIDGEVM")
        }
        noteAgentServiceStarted()
        // The user chose a pinned app to start this VM, but the installed
        // Guest Tools don't support it yet. Let the updater go first.
        if !guestStartApps, pinnedAppsWaiting?.opening != nil, !attachedToExistingProcess {
            sendCtl("BVUPDATE STARTAPPS")
        }
        // A guest reboot recreates the helper, whose display device starts at its default size
        // and reads input.ctl from its end: poll() sends the window size again.
        displayResize.deviceRestarted()
        if config.usesSecondDisplay { secondDisplay.windowsStarted() }
        applyGuestHardwareCursorSetting()
        applyGuestLinksSetting()
        applyGuestFilesSetting()
        applyPrintSetting()
        // Port forwards changed while Windows ran go again; a helper recreated since opened the start's
        // rules, so what it said of a rule no longer set is stale (the VMM reports a kept rule's failure again).
        if liveControlLines["BVNETFORWARD"] != nil { portForwardNotice.forwardsChanged() }
        for verb in liveControlLines.keys.sorted() { sendCtl(liveControlLines[verb]!) }
        extendGrownDisk()
        formatNewDataDisks()
        mountDisc()
        sendDropsWaitingForWindows()
        ownedController?.guestServiceReady()
    }

    /// The control gate is per boot generation. After a guest reset record the next harness
    /// tails agent.ctl from its own start offset, so a line appended before that generation's
    /// `BVAGENT SERVICE start` can be skipped (AGENTS.md, guest agent). `BVAGENT re-READY` restarts only
    /// the agent within the same harness and keeps the gate open.
    func handle(_ event: BvAgentEvent) {
        append(event)
        deviceShape.consume(event)
        switch event {
        case let .ready(host, _):
            agentAdvertised(host)
            if connectionState != .stopping, ownedController?.failure == nil {
                connectionState = .connected(host: host)
            }
        case .serviceStart:
            if !deferServiceUntilCaughtUp() { agentServiceStarted() }
        case let .commandOutput(label, body) where label == HvfGuestStopCommand.shutdown.line && body.contains("(1271)"):
            ownedController?.guestRefusedShutdown()
        case let .unknown(line) where HvfGuestResetRecord.matches(line):
            let recreated = line.trimmingCharacters(in: .newlines) == HvfGuestResetRecord.processRecreation
            if recreated {
                if isLinuxGuest { bootFailureNotice.reset() }
                frameSource.discardPointerInput()
                if config.usesSecondDisplay { secondDisplay.frameSource.discardPointerInput() }
            }
            guestBootChanged() // a pending Restart or Reset is done; an open confirmation is stale
            if case .connected = connectionState { connectionState = .booting }
            ownedController?.guestServiceLost()
            // A recreated VMM opens the Mac's sound, microphone, port forwards and 3D again.
            if recreated {
                disc = nil
                vmmListening = false
                liveSaveReported("BVSAVE failed: the VM restarted")
                helperLogGeneration += 1
                deviceShape = HvfDeviceShape()
                audioNotice.reset()
                portForwardNotice.reset()
                graphics3DStatus = .requested
                graphics3DNoticeDismissedRun = nil
            }
        case .unknown("BridgeVM device shape:") where isLinuxGuest && helperLogGeneration > 0:
            // Linux restarted: its new display has the default size, and no agent start says when to send the window's.
            // The new helper reads input.ctl from the end it finds just after this line.
            displayResize.deviceRestarted(dueAt: ProcessInfo.processInfo.systemUptime + 1)
            // It opened the start's port forwards before this line, and takes the current ones from the control file
            // after it: a rule removed since is not blamed, and one it still can't open is reported again.
            if liveControlLines["BVNETFORWARD"] != nil { portForwardNotice.forwardsChanged() }
        case .unknown("BVNESTED unavailable") where isLinuxGuest:
            nestedUnavailable = true
            nestedNotice = "Linux started without KVM on this Mac. Turn off nested virtualization in Hardware to stop this message."
        case .unknown("BVNESTED enabled") where isLinuxGuest:
            nestedUnavailable = false
            nestedNotice = nil
        case let .unknown(line) where line.hasPrefix("BVGUESTTOOLS failed"):
            guestToolsDriveAttached = false
            guestToolsMessage = HvfGuestTools.failed
        case let .unknown(line) where line.hasPrefix("BVGUESTTOOLS attached"):
            // The drive stays attached for the whole run, and the helper recreated at every Windows restart says so
            // again: once the agent started here (install.cmd ran), it asks for nothing.
            guestToolsDriveAttached = true
            if !guestToolsSeen { guestToolsMessage = HvfGuestTools.attached }
        case let .unknown(line) where line.hasPrefix(Self.resetAcknowledgement):
            resetAcknowledged()
        case let .unknown(line) where line.hasPrefix("BVQGA "):
            linuxAgentReported(line)
        case .unknown("BVSLEEP asleep"): guestAsleep = true
        case .unknown("BVSLEEP awake"): guestAsleep = false
        case let .unknown(line) where line.hasPrefix("BVPAUSE "):
            pauseReported(line)
        case let .unknown(line) where line.hasPrefix("BVSUSPEND "):
            suspendReported(line)
        case let .unknown(line) where line.hasPrefix("BVROLLBACK failed"):
            startRefusal = guestText(HvfRollback.failedText(line))
        case let .unknown(line) where line.hasPrefix("BVTPM failed"):
            startRefusal = guestText(HvfRuntimeStartOutcome.tpmFailed)
        case let .unknown(line) where line.hasPrefix("BVSAVE "):
            liveSaveReported(line)
        case let .unknown(line) where line.hasPrefix("BVNET "):
            portForwardNotice.consume(line)
        case let .unknown(line) where line.hasPrefix("BVDATADISK "):
            dataDiskReported(line)
        case let .unknown(line) where line.hasPrefix(HvfGuestFiles.linePrefix):
            guestFileReported(line)
        case let .unknown(line) where line.hasPrefix("BVAGENT DRAGOUT "):
            dragOutReported(line)
        case let .unknown(line) where line.hasPrefix(Self.pointerPrefix):
            guestShowsPointer = line == Self.pointerPrefix + "1"
        case .unknown("BVINPUT open"): // the VMM (probe_runtime.rs): what is written from here on is read
            vmmListening = true
            restoreDisc()
        case let .unknown(line) where line.hasPrefix("BVDISC "):
            discReported(line)
        case let .unknown(line) where line.hasPrefix("HDA ") || line.hasPrefix("BVAUDIO "):
            audioNotice.consume(line)
        case let .unknown(line) where line.hasPrefix("virtio-gpu: "):
            if let status = graphics3DStatus.reported(line) { graphics3DStatus = status }
        case let .unknown(line) where line.hasPrefix("BVSTORAGE "):
            storageReported(line)
        case let .unknown(line) where line.hasPrefix(HvfGuestLinks.linePrefix):
            guestLinkReported(line)
        case let .unknown(line) where line.hasPrefix("BVPRINT "):
            printLineReported(line)
        case let .commandOutput(label, body):
            appWindows?.iconReported(body, label: label)
            // A resumed Windows, or one that ran before the app, sent no READY to this run: it comes with INPUTCAPS.
            if label.hasPrefix("INPUTCAPS "), let ready = body.split(whereSeparator: \.isNewline)
                .map({ HvfGuestLine.text(String($0)) }).first(where: { $0.hasPrefix("BVREADY ") }) { agentAdvertised(ready) }
            displayDriverReported(body)
            guestLinksSetupReported(body, label: label)
            guestFilesSetupReported(body, label: label)
            if label == HvfGuestPrint.watchCommand || label == HvfGuestPrint.offCommand { printWatchReported(body) }
        case let .unknown(line) where line.hasPrefix("BVDISPLAY "):
            displayDriverReported(line)
        case let .unknown(line) where line.hasPrefix("BVAGENT re-READY "):
            // The agent restarted (a guest tools update): the new one says what it takes.
            agentAdvertised(line)
            guestShowsPointer = false
        case .aliveHeartbeat:
            lastHeartbeatDate = hostNow()
            lastHeartbeatAge = 0
        default:
            break
        }
    }
}
