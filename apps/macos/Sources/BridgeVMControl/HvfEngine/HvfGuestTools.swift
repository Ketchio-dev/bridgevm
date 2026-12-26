import Foundation
import SwiftUI

enum HvfGuestTools {
    static let missing = "Choose Install Guest Tools to add network drivers, clipboard sharing, and shared folders."
    /// After an install from the ISO the tools come with the first sign-in, however long Windows' setup pages take.
    static let missingAfterInstall = "Guest Tools install themselves when you first sign in to Windows. If you have already signed in, choose Install Guest Tools."
    /// BVTOOLS is the drive's label in Windows (scripts/build-guest-tools-volume.sh).
    static let nextStart = "Shut down Windows, start it again, then run install.cmd from the BVTOOLS drive."
    static let attached = "Run install.cmd from the BVTOOLS drive in Windows and approve the administrator prompt."
    static let failed = "Check the free space on your Mac, then choose Install Guest Tools again."

    static func image(_ config: HvfEngineConfig) -> URL? {
        config.libraryContext.map { URL(fileURLWithPath: $0.config.bundlePath).appendingPathComponent("metadata/bvtools.raw") }
    }

    static func attachment(_ config: HvfEngineConfig) -> String? {
        // Suspend cannot save a VM with BVTOOLS. A queued repair must not add a device on Resume.
        guard let image = image(config), FileManager.default.fileExists(atPath: image.path),
              let bundle = config.libraryContext?.config.bundlePath, !HvfSuspend.isSuspended(bundlePath: bundle),
              !FileManager.default.fileExists(atPath: config.evidenceDir + "/" + VMLibrary.agentSeenMarkerName) else { return nil }
        return image.path
    }

    /// The drive carries the signed VirtIO drivers a new VM gets: Windows from another VM app has neither the
    /// serial port the agent needs nor a network to get a driver from. Where the agent ran before, Windows has
    /// them, and an offline Mac can still repair it.
    static func build(repoRoot: URL, image: URL, agentRanHere: Bool, progress: @escaping (Int) -> Void) throws {
        var drivers: [String] = []
        do { drivers = [try HvfWindowsDriverPayloadFetch.prepare(progress: progress).payloadDirectory] } catch {
            guard agentRanHere else { throw error }
        }
        try? FileManager.default.removeItem(at: image)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [repoRoot.appendingPathComponent("scripts/build-guest-tools-volume.sh").path,
            repoRoot.appendingPathComponent("scripts/win-assets").path, image.path] + drivers
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

extension HvfEngineSession {
    /// Offered while the agent is missing, and also once an agent that ran here can't connect (an antivirus
    /// took a file, the task was deleted): only a reinstall brings that back.
    var offersGuestToolsInstall: Bool {
        showsGuestToolsStrip || (!serviceStarted && agentSilenceNotice.shown == .notConnected)
    }

    var showsGuestToolsStrip: Bool {
        !serviceStarted && (guestToolsPreparing || agentSilenceNotice.toolsMissing || guestToolsMessage != nil)
    }

    var guestToolsActionText: String? {
        if !guestToolsPreparing {
            var instruction = guestToolsMessage
            if instruction == nil, observedResume, !guestToolsDriveAttached,
               agentSilenceNotice.toolsMissing || agentSilenceNotice.shown == .notConnected,
               HvfGuestTools.attachment(config) != nil { instruction = HvfGuestTools.nextStart }
            guard instruction == HvfGuestTools.attached || instruction == HvfGuestTools.nextStart else { return instruction }
            let resume = isSuspended ? "Resume Windows first. " : ""
            if config.rollback {
                return resume + "To keep Guest Tools, copy important files outside the VM before shutdown. With Windows off, turn off Discard changes at shutdown in Settings › Disk, then start Windows. "
                    + HvfGuestTools.attached
            }
            return resume.isEmpty ? instruction : resume + HvfGuestTools.nextStart
        }
        if let percent = guestToolsDownloadPercent, percent < 100 { return "Downloading Windows drivers… \(percent)%" }
        return "Preparing Guest Tools…"
    }

    func prepareGuestTools() {
        guard !serviceStarted, !guestToolsPreparing, let image = HvfGuestTools.image(config) else { return }
        guestToolsPreparing = true
        let marker = agentSeenMarker, root = repoRoot
        let serviceStarts = guestToolsServiceStarts
        let driveInWindows = guestToolsDriveAttached && connectionState != .stopped
        Task {
            defer {
                guestToolsPreparing = false
                guestToolsDownloadPercent = nil
            }
            do {
                if !driveInWindows {
                    try await Task.detached {
                        try HvfGuestTools.build(repoRoot: root, image: image,
                                                agentRanHere: FileManager.default.fileExists(atPath: marker.path)) { percent in
                            Task { @MainActor in if self.guestToolsPreparing { self.guestToolsDownloadPercent = percent } }
                        }
                    }.value
                }
                // Even if Windows has already restarted, a service start supersedes this repair.
                guard guestToolsServiceStarts == serviceStarts else { return }
                // The drive is attached only while no agent was seen here (attachment): a reinstall brings it back,
                // and the next SERVICE start writes the marker again.
                if (try? FileManager.default.removeItem(at: marker)) != nil, config.rollback {
                    guestToolsRepairRemovedMarker = true
                }
                // Stopped: the next start attaches the drive. Running with it already attached: no restart needed.
                let attaches = connectionState == .stopped || driveInWindows
                guestToolsMessage = attaches ? HvfGuestTools.attached : HvfGuestTools.nextStart
            } catch {
                guard guestToolsServiceStarts == serviceStarts else { return }
                guestToolsMessage = (error as? HvfWindowsDriverPayloadFetch.Failure)?.message ?? HvfGuestTools.failed
            }
        }
    }
}

struct HvfGuestToolsStrip: View {
    @ObservedObject var session: HvfEngineSession
    @ObservedObject var notice: HvfAgentSilenceNotice
    @State private var dismissed = false

    init(session: HvfEngineSession) {
        self.session = session
        self.notice = session.agentSilenceNotice
    }

    var body: some View {
        let needsTools = session.showsGuestToolsStrip
        Group {
            if needsTools && !dismissed {
                HvfNoticeStrip(identifier: "bridgevm.display.guest-tools", title: "Guest Tools notice",
                               announcement: session.guestToolsActionText ?? notice.text ?? "", dismiss: { dismissed = true }) {
                    VStack(alignment: .leading, spacing: 6) {
                        if session.guestToolsActionText == nil {
                            Text(notice.text ?? "").fixedSize(horizontal: false, vertical: true)
                        }
                        HvfGuestToolsAction(session: session)
                    }
                }
            }
        }
        .onChange(of: needsTools) { _, needed in
            if !needed { dismissed = false }
        }
    }
}

struct HvfGuestToolsAction: View {
    @ObservedObject var session: HvfEngineSession
    @ObservedObject var notice: HvfAgentSilenceNotice

    init(session: HvfEngineSession) {
        self.session = session
        self.notice = session.agentSilenceNotice
    }

    var body: some View {
        if session.offersGuestToolsInstall {
            VStack(alignment: .leading, spacing: 6) {
                if let text = session.guestToolsActionText { Text(text).font(.callout).monospacedDigit() }
                Button("Install Guest Tools", action: session.prepareGuestTools)
                    .disabled(session.guestToolsPreparing)
                    .accessibilityIdentifier("bridgevm.runtime.guest-tools.install")
            }
        }
    }
}
