import SwiftUI

/// Ask the guest which sectors are unused. Only the NVMe device handles
/// the resulting TRIM requests, in the same order as Windows' other I/O.
enum HvfDiskReclaim: Equatable {
    case idle, working, unconfirmed
    case finished(allocatedBefore: UInt64?)

    static let command = HvfDisplayDriverInstall.encodedPowerShell("""
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'
        $drive = $env:SystemDrive[0]
        Optimize-Volume -DriveLetter $drive -ReTrim -ErrorAction Stop
        'BVRETRIM done'
        """)

    func message(allocatedNow: UInt64?) -> String {
        switch self {
        case .idle:
            return "Ask Windows to return unused space on its system drive to your Mac. The virtual disk keeps its size."
        case .working:
            return "Reclaiming unused space on the Windows system drive…"
        case .unconfirmed:
            return "Windows didn’t confirm the request. Wait for Guest Tools to connect and try again."
        case .finished(let before):
            guard let before, let allocatedNow else {
                return "Windows finished. Choose Refresh Library to check Allocated on Mac."
            }
            if allocatedNow < before {
                let saved = LibraryDiskUsage.sizeText(before - allocatedNow)
                return "The disk file uses \(saved) less than before the request. Snapshots or copies may still use that space."
            }
            return "Windows finished. The disk file uses \(LibraryDiskUsage.sizeText(allocatedNow)) on your Mac. It may take a moment to shrink."
        }
    }
}

extension HvfEngineSession {
    var reclaimUnavailable: String? {
        if diskSyncNotice.trimReported { return HvfDiskSyncNotice.trimText }
        if discardsChangesAtShutdown {
            return "Reclaim Space is unavailable while Discard changes at shutdown is on."
        }
        if pause.holdsInput || guestAsleep { return "Resume Windows to reclaim unused space." }
        guard !isLinuxGuest, persistsLibraryPreferences, HvfDisplayDriverInstall.agentReady(self),
              restartRequest == nil else {
            return "Run Windows and wait for Guest Tools to connect to reclaim unused space."
        }
        return nil
    }

    @discardableResult
    func reclaimDiskSpace(runner: HvfDisplayDriverInstall.Runner? = nil) -> Task<Void, Never>? {
        guard diskSyncNotice.reclaim != .working, reclaimUnavailable == nil,
              let saved = config.libraryContext?.config else { return nil }
        let boot = guestBoot
        diskSyncNotice.reclaim = .working
        return Task { @MainActor in
            let before = await Task.detached { LibraryDiskUsage.read(saved)?.allocated }.value
            guard guestBoot == boot else { return }
            guard reclaimUnavailable == nil else {
                diskSyncNotice.reclaim = .idle
                return
            }
            let run = runner ?? { command, timeout in
                await HvfDisplayDriverInstall.runInGuest(command, session: self, timeout: timeout)
            }
            let reply = await run(HvfDiskReclaim.command, 180)
            guard guestBoot == boot else { return }
            guard reply.code == 0, reply.output.contains("BVRETRIM done") else {
                diskSyncNotice.reclaim = .unconfirmed
                return
            }
            diskSyncNotice.reclaim = .finished(allocatedBefore: before)
        }
    }
}

struct HvfDiskReclaimSetting: View {
    @ObservedObject var session: HvfEngineSession
    @ObservedObject var disk: HvfDiskSyncNotice
    @State private var allocated: UInt64?

    var body: some View {
        let busy = disk.reclaim == .working
        let unavailable = session.reclaimUnavailable
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Unused space")
                Spacer()
                if busy {
                    ProgressView().controlSize(.small).accessibilityLabel("Reclaiming disk space")
                }
                Button("Reclaim Space") { session.reclaimDiskSpace() }
                    .disabled(busy || unavailable != nil)
                    .accessibilityIdentifier("bridgevm.runtime.disk-reclaim")
            }
            Text(unavailable ?? disk.reclaim.message(allocatedNow: allocated))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("bridgevm.runtime.disk-reclaim.status")
        }
        // APFS can report the decrease several seconds after Windows finishes.
        // Keep the result current only while this setting is on screen.
        .task(id: disk.reclaim) {
            allocated = nil
            guard case .finished(.some) = disk.reclaim, let saved = session.config.libraryContext?.config else { return }
            while !Task.isCancelled {
                let now = await Task.detached(priority: .utility) { LibraryDiskUsage.read(saved)?.allocated }.value
                guard !Task.isCancelled else { return }
                allocated = now
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
