import BridgeVMRuntimeIO
import SwiftUI

/// An experimental ARM64 Linux VM on the same engine, session and display as a Windows VM. BridgeVM's guest
/// agent is not in it: no app windows, and no TPM. Linux mounts its shared folder itself, and copied text goes through
/// spice-vdagent. If Linux runs
/// qemu-guest-agent, that sets the clock after a suspend, takes dropped files and runs vmctl.py's commands.
enum HvfLinuxGuest {
    static let bootMode = "linux-hvf"
    static let label = "Linux · Experimental"
    static let clockNotice = "Linux’s clock may be behind. BridgeVM will try to set it automatically when qemu-guest-agent responds. If the clock stays behind, check that the agent is installed and running in Linux."

    /// The app's sentences name Windows. The ones a Linux VM shares name Linux.
    static func text(_ sentence: String, linux: Bool) -> String {
        guard linux else { return sentence }
        func wording(_ text: Substring) -> String {
            text.replacingOccurrences(of: "Windows Defender Firewall", with: "the firewall in Linux")
                .replacingOccurrences(of: "Windows", with: "Linux")
                .replacingOccurrences(of: "Linux key", with: "Windows key")
        }
        // Quoted names (drives, snapshots) come from the user, not from our guest wording.
        if let start = sentence.firstIndex(of: "“"), let end = sentence.lastIndex(of: "”"), start < end {
            return wording(sentence[..<start]) + sentence[start...end] + wording(sentence[sentence.index(after: end)...])
        }
        return wording(sentence[...])
    }

    /// A sparse disk to install on: it takes Mac storage only as Linux writes.
    static func writeEmptyDisk(to url: URL, gib: Int) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(gib) << 30)
    }

    /// An empty UEFI variable store, as the firmware's own template (ArmVirtQemu): the firmware then starts
    /// the disk's fallback loader, EFI/BOOT/BOOTAA64.EFI, and Secure Boot has no keys. A 256 KiB store, the
    /// working block and the spare area are erased flash; the rest of the 64 MiB bank is zero and stays a hole.
    static func writeEmptyVars(to url: URL) throws {
        func bytes(_ hex: String) -> [UInt8] {
            stride(from: 0, to: hex.count, by: 2).map { offset in
                let start = hex.index(hex.startIndex, offsetBy: offset)
                return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
            }
        }
        var flash = Data(repeating: 0xff, count: 0xc0000)
        let volumeAndStoreHeader = bytes("00000000000000000000000000000000" + "8d2bf1ff96768b4ca9852747075b4f50"
            + "00000c00000000005f465648fffe0400" + "48002809000000020300000000000400" + "0000000000000000"
            + "782cf3aa7b949a43a1802e144ec37792" + "b8ff03005afe000000000000")
        let workingBlockHeader = bytes("2b29589e687c7d49a0ce6500fd9f1b955be7c686feffffffe0ff030000000000")
        flash.replaceSubrange(0..<volumeAndStoreHeader.count, with: volumeAndStoreHeader)
        flash.replaceSubrange(0x40000..<0x40000 + workingBlockHeader.count, with: workingBlockHeader)
        try flash.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: VMLibrary.windowsHVFVarsBytes)
    }
}

extension HvfLinuxGuest {
    /// Where the VMM has Linux mount the folder (virtio_fs).
    static let sharedFolderPath = "/media/Mac"
    static let sharedFolderText = "Linux mounts the folder read-only at \(sharedFolderPath) on the next start. "
        + "Automatic mounting requires systemd 254 or later and virtiofs support."
}

extension VMConfig {
    var isLinux: Bool { bootMode == HvfLinuxGuest.bootMode }

    /// On unless switched off. A Linux VM made before Linux could share says nothing and stays off.
    var sharesClipboard: Bool { clipboardSyncEnabled ?? !isLinux }
    mutating func setSharesClipboard(_ on: Bool) { clipboardSyncEnabled = on == !isLinux ? nil : on }
}

extension HvfEngineSession {
    var isLinuxGuest: Bool { config.linuxGuest }

    /// A `BVQGA` line from run.log (the probe's qemu_guest_agent.rs).
    func linuxAgentReported(_ line: String) {
        switch line {
        case "BVQGA ready": linuxAgentReady = true
        case "BVQGA lost": linuxAgentReady = false
        case "BVQGA clock behind": pauseNotice = HvfLinuxGuest.clockNotice
        case "BVQGA clock set" where pauseNotice == HvfLinuxGuest.clockNotice: pauseNotice = nil
        default: break
        }
    }

    /// Shut Down again, when the power button did not do it: Linux's agent shuts it down without asking anyone.
    func askLinuxAgentToShutDown() -> Bool {
        linuxAgentReady && (try? HvfControlFileAppend.appendLine("BVQGA shutdown", to: config.ctlFilePath)) != nil
    }

    func guestText(_ sentence: String) -> String { HvfLinuxGuest.text(sentence, linux: isLinuxGuest) }
}

/// Over a sleeping Linux VM's dark or frozen display. Clicks go through it to the display, which wakes Linux.
struct HvfAsleepDisplayOverlay: View {
    @ObservedObject var session: HvfEngineSession
    static let text = "Linux is asleep. Press a key or click to wake it."

    var body: some View {
        if session.guestAsleep, !session.pause.holdsInput {
            Label(Self.text, systemImage: "moon.zzz")
                .padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding(16)
                .allowsHitTesting(false)
                .accessibilityIdentifier("bridgevm.display.asleep")
                .onAppear { HvfNoticeAnnouncement.post(Self.text) }
        }
    }
}

private struct HvfLinuxGuestKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Set over a Linux VM's display, dashboard and settings, for the views that know no session.
    var hvfLinuxGuest: Bool {
        get { self[HvfLinuxGuestKey.self] }
        set { self[HvfLinuxGuestKey.self] = newValue }
    }
}

/// A sentence that names the VM's own system.
struct HvfGuestText: View {
    let sentence: String
    @Environment(\.hvfLinuxGuest) private var linux
    init(_ sentence: String) { self.sentence = sentence }
    var body: some View { Text(HvfLinuxGuest.text(sentence, linux: linux)) }
}
