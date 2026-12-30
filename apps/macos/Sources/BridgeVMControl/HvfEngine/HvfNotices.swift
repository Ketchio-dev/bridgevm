import SwiftUI

/// Shows what one notice object says now. The session's own changes don't cover the objects it holds.
struct HvfObserving<Object: ObservableObject, Content: View>: View {
    @ObservedObject private var object: Object
    private let content: (Object) -> Content

    init(_ object: Object, @ViewBuilder content: @escaping (Object) -> Content) {
        self.object = object
        self.content = content
    }

    var body: some View { content(object) }
}

/// One line of a VM's dashboard: what happened, and under it what to do. Nothing without a text.
struct HvfNoticeRow: View {
    let id: String
    let symbol: String
    let text: String?
    var help: String?
    var warning = false

    var body: some View {
        if let text {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    HvfGuestText(text).font(.callout).foregroundStyle(warning ? .primary : .secondary)
                    if let help { HvfGuestText(help).font(.caption).foregroundStyle(.secondary) }
                }
            } icon: {
                Image(systemName: symbol).foregroundStyle(warning ? Color.orange : .secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("bridgevm.runtime." + id)
        }
    }
}

extension HvfEngineSession {
    var dashboardWakeNotice: String? {
        guard isLinuxGuest, guestAsleep, vmmControlAvailable,
              LibraryDashboardRuntimeState(session: self, observedRunning: false) == .running else { return nil }
        return "Linux is asleep. Choose Open Display, then press a key or click to wake it."
    }

    var sharedFolderNotice: (text: String, help: String)? {
        guard isLinuxGuest, let path = config.shareHostDir else {
            return shareRootNotice.displayed ?? shareRootNotice.copyNotice(config.additionalWindowsFolders)
        }
        if shareRootNotice.missingFolder == nil, !shareRootNotice.isBlocked {
            guard shareRootNotice.needsReopen else { return shareRootNotice.displayed }
            return ("Close and reopen affected shared files in Linux.",
                    "Some files in \(HvfLinuxGuest.sharedFolderPath) were unavailable or changed while the VM was suspended.")
        }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return ("Linux can’t read the shared folder “\(name)”.",
                "Reconnect its drive or put the folder back in its original location on your Mac. Then reopen \(HvfLinuxGuest.sharedFolderPath) in Linux. " +
                "If Linux can’t read a file you had open before the VM was suspended, close and reopen it.")
    }
}

/// The notices under a VM's dashboard buttons.
struct HvfDashboardNotices: View {
    @ObservedObject var session: HvfEngineSession

    var body: some View {
        HvfDiskNoticeStrips(session: session)
        HvfNoticeRow(id: "asleep.notice", symbol: "moon.zzz", text: session.dashboardWakeNotice)
        HvfObserving(session.sleepPrevention) { power in
            HvfNoticeRow(id: "memory.notice", symbol: "memorychip", text: power.sharedMemoryNotice(for: session.sleepPreventionID))
        }
        HvfKeepAwakeNotice(power: session.sleepPrevention, runtime: session.sleepPreventionID)
        HvfObserving(session.agentSilenceNotice) {
            let waiting = $0.shown == .awaitingFirstConnection
            HvfNoticeRow(id: "agent-silence.notice", symbol: waiting ? "info.circle" : "exclamationmark.triangle",
                         text: !session.serviceStarted && session.guestToolsActionText != nil ? nil : $0.text, warning: !waiting)
        }
        HvfGuestToolsAction(session: session)
        HvfObserving(session.shareRootNotice) {
            let notice = session.sharedFolderNotice
            HvfNoticeRow(id: "share.notice", symbol: "folder.badge.questionmark", text: notice?.text,
                         help: notice?.help, warning: true)
                // Already guest-specific. A Mac folder name can itself contain “Windows”.
                .environment(\.hvfLinuxGuest, false)
            let recovery = $0.recoveredCopyNotice
            HvfNoticeRow(id: "share.recoveredCopy", symbol: "doc.on.doc", text: recovery?.text, help: recovery?.help)
        }
        HvfObserving(session.portForwardNotice) {
            HvfNoticeRow(id: "port-forward.notice", symbol: "network.slash", text: $0.text)
        }
        HvfObserving(session.audioNotice) { HvfNoticeRow(id: "audio.notice", symbol: "speaker.slash", text: $0.text) }
        HvfObserving(session.camera) { HvfNoticeRow(id: "camera.notice", symbol: "video", text: $0.status) }
        HvfNoticeRow(id: "microphone.notice", symbol: "mic.slash", text: session.microphoneNotice())
        HvfObserving(session.agentUpdateNotice) {
            HvfNoticeRow(id: "agent-update.notice", symbol: "arrow.triangle.2.circlepath", text: $0.text)
        }
        HvfObserving(session.clipboardImageNotice) {
            HvfNoticeRow(id: "clipboard.image.notice", symbol: $0.displayed?.symbol ?? "photo", text: $0.displayed?.text,
                         help: $0.displayed?.help, warning: true)
        }
        HvfObserving(session.guestLinkNotice) { HvfNoticeRow(id: "guest-links.notice", symbol: "link", text: $0.text) }
        HvfObserving(session.printNotice) { HvfNoticeRow(id: "print-to-mac.notice", symbol: "printer", text: $0.text) }
    }
}

/// Shown on each running VM and Windows install while BridgeVM can't keep the Mac awake
/// (ControlAppPower.keepAwakeNotice), instead of only in the log.
struct HvfKeepAwakeNotice: View {
    let power: ControlAppPower
    let runtime: UUID

    var body: some View {
        HvfObserving(power) {
            HvfNoticeRow(id: "keep-awake.notice", symbol: "exclamationmark.triangle", text: $0.keepAwakeNotice(for: runtime), warning: true)
        }
    }
}

/// The notices over the VM display (HvfLiveDisplaySurface), and in App Windows' notice panel while App Windows hides
/// the VM window.
struct HvfDisplayNoticeStrips: View {
    @ObservedObject var session: HvfEngineSession
    /// Counts the snapshot sentences: each is a new strip, said again.
    @State private var snapshotNotices = 0

    /// A key or click Windows never confirmed ends the agent's route, which is never asked to repeat it, and input
    /// goes through the VMM's keyboard and mouse until the agent or Windows restarts. Those type characters at US key
    /// positions (xhci_hid_input), take other text only through the Windows clipboard, have no middle button and
    /// scroll in whole vertical notches.
    static let inputStopped = "Windows stopped confirming input, so BridgeVM switched to basic keyboard and mouse, which types as a US keyboard; restart Windows to get full input back."

    /// Why the VM runs on after a Pause or Suspend. Linux's clock notice comes with every resume, usually until its
    /// agent sets the clock a moment later: it stays on the dashboard.
    private var pauseFailure: String? {
        session.pause == .running && session.pauseNotice != HvfLinuxGuest.clockNotice ? session.pauseNotice : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HvfRunFailureStrip(session: session)
            HvfStopWaitStrip(session: session)
            // While it is paused, the overlay says it (HvfPausedDisplayOverlay). A new sentence is a new strip, said again.
            HvfTextStrip(id: "bridgevm.display.pause-failed", title: "pause and suspend notice",
                         text: pauseFailure, warning: true) { session.pauseNotice = nil }
                .id(pauseFailure)
            HvfObserving(session.agentSilenceNotice) { notice in
                HvfTextStrip(id: "bridgevm.display.agent-silence", title: "Guest Tools connection notice",
                             text: session.showsGuestToolsStrip ? nil : notice.windowConnectionWarning, warning: true) { notice.dismissInWindow() }
            }
            // The driver reports only changes, so a closed notice returns when input stops again.
            HvfTextStrip(id: "bridgevm.display.input-stopped", title: "keyboard and mouse notice",
                         text: session.inputStopped ? Self.inputStopped : nil, warning: true) { session.inputStopped = false }
            HvfGuestToolsStrip(session: session)
            HvfObserving(session.audioNotice) { audio in
                HvfTextStrip(id: "bridgevm.display.sound", title: "sound notice", text: audio.changeFailure) {
                    audio.changeFailure = nil
                }
            }
            HvfCameraNotice(camera: session.camera)
            HvfDisplayDriverNoticeView(session: session)
            HvfTextStrip(id: "bridgevm.display.resolution", title: "resolution notice", text: session.resolutionNotice) {
                session.resolutionNotice = nil
            }
            HvfTextStrip(id: "bridgevm.nested-virtualization", title: "Nested virtualization notice", text: session.nestedNotice) {
                session.nestedNotice = nil
            }
            HvfTextStrip(id: "bridgevm.display.graphics-3d", title: "3D graphics notice", text: session.graphics3DNotice) {
                session.graphics3DNoticeDismissedRun = session.ownedController?.identity.token
            }
            HvfDiskNoticeStrips(session: session)
            HvfTextStrip(id: "bridgevm.storage.extend", title: "disk resize notice", text: session.diskExtendProblem) {
                session.diskExtendProblem = nil
            }
            HvfTextStrip(id: "bridgevm.storage.data-disk", title: "data disk notice", text: session.dataDiskNotice) {
                session.dataDiskNotice = nil
            }
            HvfObserving(session.snapshotModel) { model in
                let notice = session.quickSnapshotNotice
                let text = notice == model.status ? model.diskStatus ?? notice : notice
                HvfTextStrip(id: "bridgevm.storage.snapshot", title: "snapshot notice", text: text,
                             warning: model.failed) { session.quickSnapshotNotice = nil }
            }
                // Not the text: a snapshot failing at once like the last one would leave it the same, unsaid.
                .id(snapshotNotices)
                .onReceive(session.$quickSnapshotNotice.dropFirst()) { _ in snapshotNotices += 1 }
            HvfTextStrip(id: "bridgevm.storage.disc", title: "disc notice", text: session.discNotice) { session.discNotice = nil }
            HvfTextStrip(id: "bridgevm.runtime.drag-out", title: "dragged files notice", text: session.dragOutNotice) {
                session.dragOutNotice = nil
            }
            // A new sentence is a new strip, said again.
            HvfObserving(session.printNotice) { notice in
                HvfTextStrip(id: "bridgevm.display.print-to-mac", title: "printing notice", text: notice.text) { notice.show(nil) }
                    .id(notice.text)
            }
            HvfObserving(session.guestLinkNotice) { notice in
                HvfTextStrip(id: "bridgevm.display.guest-links", title: "link notice", text: notice.text) { notice.show(nil) }
                    .id(notice.text)
            }
        }
    }
}

/// The VM's disk: nothing on it to start, a failed save, a drive that can't shrink the file, little space left. Over
/// the display and on the dashboard.
struct HvfDiskNoticeStrips: View {
    let session: HvfEngineSession

    var body: some View {
        HvfObserving(session.bootFailureNotice) { notice in
            HvfTextStrip(id: "bridgevm.runtime.boot-failure", title: "startup problem notice",
                         text: notice.dismissed ? nil : notice.text,
                         action: session.config.installerISO == nil ? (HvfStartRemedy.newVM.rawValue, ControlLibraryCommands.newVM) : nil) { notice.dismiss() }
        }
        HvfObserving(session.diskSyncNotice) { notice in
            HvfTextStrip(id: "bridgevm.storage.durability", title: "disk save notice",
                         text: notice.isVisible ? HvfDiskSyncNotice.text : nil) { notice.dismiss() }
            HvfTextStrip(id: "bridgevm.storage.trim-unsupported", title: "disk file size notice",
                         text: notice.trimUnsupportedVisible ? HvfDiskSyncNotice.trimText : nil) { notice.dismissTrimUnsupported() }
        }
        HvfObserving(session.lowSpaceNotice) { notice in
            HvfTextStrip(id: "bridgevm.storage.low-space", title: "low disk space notice", text: notice.text) { notice.dismiss() }
        }
    }
}

private struct HvfCameraNotice: View {
    @ObservedObject var camera: HvfMacCamera

    var body: some View {
        let disconnect: @MainActor () -> Void = { camera.disconnect() }
        HvfTextStrip(id: "bridgevm.display.camera", title: "camera notice",
                     text: camera.dismissed ? nil : camera.status, warning: camera.problem != nil,
                     action: camera.active ? ("Disconnect", disconnect) : nil) {
            camera.dismissed = true
        }
    }
}

/// A strip with one sentence. Nothing without a text.
struct HvfTextStrip: View {
    let id: String
    let title: String
    let text: String?
    var warning = false
    var action: (title: String, perform: @MainActor () -> Void)?
    let dismiss: () -> Void

    var body: some View {
        if let text {
            HvfNoticeStrip(identifier: id, title: title, announcement: text, dismiss: dismiss) {
                if warning { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true) }
                HvfGuestText(text).fixedSize(horizontal: false, vertical: true)
                if let action { Button(action.title, action: action.perform).fixedSize() }
            }
        }
    }
}

/// Shared presentation for actionable, dismissible notices over the VM display. A dozen can stack there,
/// so VoiceOver names each by its `title`, a short plain name such as "low disk space notice".
struct HvfNoticeStrip<Content: View>: View {
    let identifier: String
    let title: String
    /// The strip's sentence, said once as the strip appears over the display (`hvfAnnouncesNotices`).
    let announcement: String
    let dismiss: () -> Void
    @ViewBuilder var content: () -> Content
    @Environment(\.hvfAnnouncesNotices) private var announces
    @Environment(\.hvfLinuxGuest) private var linux

    static func dismissLabel(_ title: String) -> String { "Dismiss the \(title)" }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            content()
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .help(Self.dismissLabel(title))
                .accessibilityLabel(Self.dismissLabel(title))
                .accessibilityIdentifier(identifier + ".close")
        }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: 640)
            .padding(8)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)
            .accessibilityIdentifier(identifier)
            .onAppear { if announces { HvfNoticeAnnouncement.post(HvfLinuxGuest.text(announcement, linux: linux)) } }
    }
}

/// The Windows display is a picture VoiceOver can't describe, so a notice appearing over it would go
/// unheard. The dashboard and Settings show some of the same notices in lists VoiceOver reads as usual,
/// and stay quiet, so a notice shown in two windows is said once.
enum HvfNoticeAnnouncement {
    @MainActor static var post: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
}

private struct HvfAnnouncesNoticesKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Set over the VM display (HvfLiveDisplaySurface), or in App Windows' notice panel while App Windows hides it.
    var hvfAnnouncesNotices: Bool {
        get { self[HvfAnnouncesNoticesKey.self] }
        set { self[HvfAnnouncesNoticesKey.self] = newValue }
    }
}
