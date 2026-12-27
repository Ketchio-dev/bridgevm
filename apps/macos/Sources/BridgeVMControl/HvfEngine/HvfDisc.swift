import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The disc drive of a running VM: input.ctl `DISC insert <path>` and `DISC eject` (the probe's nvme/disc.rs).
/// Windows sees a read-only volume "BVDISC" with the image in it as `disc.iso`, and Guest Tools mounts that as a
/// DVD drive; without them the user opens the file. The drive is empty again after Windows shuts down.
enum HvfDisc {
    /// Right after Windows starts, Guest Tools’ own startup commands go first and everything is slow: 137 s, measured.
    static let mountTimeout: TimeInterval = 300
    static let unmounted = "The disc image is in Windows’ BVDISC drive. Open disc.iso there to use it."
    static let insertFailed = "BridgeVM couldn’t read that disc image. Check that the file is an ISO and its drive is connected."

    /// Mounts the disc once Windows has found its volume, hides that volume's drive letter, and prints
    /// `BVDISC mounted <letter>`. A disc a resumed Windows still has mounted is only reported.
    static let mountCommand: String = {
        let script = """
            $ErrorActionPreference = 'Stop'
            for ($i = 0; $i -lt 40 -and -not $v; $i++) {
              if ($i) { Start-Sleep -Milliseconds 500 }
              $v = Get-Volume | Where-Object FileSystemLabel -eq 'BVDISC' | Select-Object -First 1
            }
            $path = $v.Path + 'disc.iso'
            $image = Get-DiskImage -ImagePath $path
            if (-not $image.Attached) { $image = Mount-DiskImage -ImagePath $path -PassThru }
            for ($i = 0; $i -lt 20 -and -not $letter; $i++) { $letter = ($image | Get-Volume).DriveLetter; Start-Sleep -Milliseconds 250 }
            if ($v.DriveLetter) { mountvol.exe ($v.DriveLetter + ':') /D | Out-Null }
            'BVDISC mounted ' + $letter
            """
        let encoded = Data(script.utf16.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] }).base64EncodedString()
        return "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand \(encoded)"
    }()

    static func mountNotice(reply: String, name: String) -> String {
        guard let letter = reply.firstMatch(of: #/BVDISC mounted ([A-Z])/#) else { return unmounted }
        return "“\(name)” is in Windows as drive \(letter.1):"
    }

    @MainActor static func choose(linux: Bool) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["iso", "cdr", "udf"].compactMap { UTType(filenameExtension: $0) }
        panel.message = linux ? "Choose an ISO to read in Linux. This won’t change the installer ISO."
            : "Choose a disc image (ISO) for Windows."
        panel.prompt = "Insert"
        return panel.runModal() == .OK ? panel.url : nil
    }
}

extension HvfEngineSession {
    var discAvailable: Bool { pauseAvailable && pause == .running && !guestAsleep && restartRequest == nil }

    func chooseDisc(using choose: @MainActor (Bool) -> URL? = HvfDisc.choose) -> String? {
        let boot = guestBoot
        guard discAvailable, let url = choose(isLinuxGuest) else { return nil }
        guard boot == guestBoot, discAvailable else { return "The VM changed. Choose the disc image again." }
        return insertDisc(url)
    }

    /// Returns why the request could not be sent, or nil. The probe's `BVDISC` line says how it went.
    func insertDisc(_ url: URL) -> String? {
        guard !url.path.contains(where: \.isNewline) else { return "Rename the disc image so its path has no line break, then try again." }
        guard discAvailable, appendVMMControl("DISC insert \(url.path)") else { return "Wait for the VM to be running before inserting a disc image." }
        askedDiscs.insert(url.path)
        return nil
    }

    func ejectDisc() -> String? {
        guard discAvailable, appendVMMControl("DISC eject") else { return "Couldn’t eject the image. Check that the VM is running and try again." }
        chosenDisc = nil
        return nil
    }

    /// A `BVDISC` line from run.log, which a reattached app reads from its start.
    func discReported(_ line: String) {
        if line.hasPrefix("BVDISC inserted: ") {
            disc = String(line.dropFirst("BVDISC inserted: ".count))
            if let selected = askedDiscs.first(where: { $0 == disc }) { chosenDisc = selected }
            if isLinuxGuest {
                discNotice = "Open the read-only BVDISC volume in Linux, then open disc.iso inside it."
            } else { mountDisc() }
        } else if line.hasPrefix("BVDISC failed: ") {
            if disc == nil { chosenDisc = nil }
            discNotice = HvfDisc.insertFailed
        } else if line.hasPrefix("BVDISC ejected") {
            disc = nil
            chosenDisc = nil
        }
    }

    /// Suspend and live snapshots both read the inserted image’s metadata. The probe reports only
    /// the OS error, so check the user’s selection, never a path learned from run.log.
    func discSaveFailure(_ line: String) -> String? {
        guard line.hasSuffix("(os error \(ENOENT))") || line.hasSuffix("(os error \(EACCES))"),
              let chosenDisc, disc == chosenDisc, !FileManager.default.isReadableFile(atPath: chosenDisc) else { return nil }
        let name = URL(fileURLWithPath: chosenDisc).lastPathComponent
        return "BridgeVM can’t read “\(name)”. Put the disc image back in its original location or choose Eject Disc Image, then try again."
    }

    /// Has Windows mount an inserted disc; before Guest Tools start, `agentServiceStarted` asks again.
    @discardableResult
    func mountDisc(runner: HvfDisplayDriverInstall.Runner? = nil) -> Task<Void, Never>? {
        guard !isLinuxGuest, let disc, serviceStarted, !readingRunLogBacklog else { return nil }
        let run = runner ?? { [weak self] command, timeout in
            guard let self else { return ("", -1) }
            return await HvfDisplayDriverInstall.runInGuest(command, session: self, timeout: timeout)
        }
        let insertion = discInsertion, boot = guestBoot
        return Task { @MainActor in
            guard discInsertion == insertion, guestBoot == boot else { return }
            let reply = await run(HvfDisc.mountCommand, HvfDisc.mountTimeout)
            // A failed replacement leaves this disc in the drive, but its letter must not hide the failure.
            guard discInsertion == insertion, guestBoot == boot, discNotice != HvfDisc.insertFailed else { return }
            discNotice = HvfDisc.mountNotice(reply: reply.output, name: URL(fileURLWithPath: disc).lastPathComponent)
        }
    }

    /// A Windows restart starts a new VM process with an empty drive. Once it reads input.ctl, the disc the user chose
    /// here goes back in; a path is never taken from the log for that.
    func restoreDisc() {
        if disc == nil, let chosenDisc { _ = appendVMMControl("DISC insert \(chosenDisc)") }
    }
}

/// Insert or eject, for the VM's menu in the library.
@MainActor
struct HvfDiscMenuItem: View {
    @ObservedObject var session: HvfEngineSession

    var body: some View {
        if session.discAvailable {
            Button("Insert Disc Image…", systemImage: "opticaldisc") {
                HvfPauseControl<EmptyView>.tell(session.chooseDisc())
            }
            .accessibilityIdentifier("bridgevm.library.vm.insert-disc")
            if session.disc != nil {
                Button("Eject Disc Image", systemImage: "eject") { HvfPauseControl<EmptyView>.tell(session.ejectDisc()) }
                    .accessibilityIdentifier("bridgevm.library.vm.eject-disc")
            }
        }
    }
}
