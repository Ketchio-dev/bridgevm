import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// "Open Windows files on Mac" (vm.json `openGuestFilesOnMac`, nil = off). On, the app adds "Open on Mac" to the
/// menu Windows shows for a file (HKCU only). Its handler appends `file:<path>` to the link file the agent watches
/// (HvfGuestLinks), the probe logs `BVAGENT OPENFILE at=<unix_ms> <b64(path)>`, and the app gets the file: its own
/// copy when it lies in the shared folder, else a new copy in Downloads, fetched as a dragged file is (HvfDragOut).
/// Windows asks, so a program in Windows can too: only documents, pictures, sound and video open by themselves;
/// anything else is shown in Finder. Copies carry the quarantine mark.
enum HvfGuestFiles {
    static let linePrefix = "BVAGENT OPENFILE "
    /// Files waiting or still coming. A selection of many files runs the handler for each.
    static let mostWaiting = 15

    /// bv-open-file.ps1, run as `powershell.exe ... -File "<it>" "%1"`: the path is its one argument and only data.
    static let handlerScript = #"""
# BridgeVM: opens a Windows file on the Mac. Windows runs this as
#   powershell.exe ... -File "<this file>" "%1"
if ($args.Count -ne 1) { exit 2 }
$p = [string]$args[0]
if ($p -notmatch '\A[A-Za-z]:\\[^\x00-\x1f\x7f"<>|?*:]+\z' -or -not [IO.File]::Exists($p)) { exit 2 }
$bytes = [Text.Encoding]::UTF8.GetBytes('file:' + $p)
if ($bytes.Length -gt 2048) { exit 2 }
$dir = Join-Path $env:LOCALAPPDATA 'BridgeVM'
$file = Join-Path $dir 'open-links.txt'
$line = [Text.Encoding]::ASCII.GetBytes([Convert]::ToBase64String($bytes) + "`r`n")
[void][IO.Directory]::CreateDirectory($dir)
for ($try = 0; $try -lt 40; $try++) {
    try {
        # Past 64 KB the file starts again; the agent reads from its start when it is shorter.
        $mode = [IO.FileMode]::Append
        if ([IO.File]::Exists($file) -and (New-Object IO.FileInfo $file).Length -gt 65536) { $mode = [IO.FileMode]::Create }
        $stream = New-Object IO.FileStream($file, $mode, ([IO.FileAccess]::Write), ([IO.FileShare]::Read))
        try { $stream.Write($line, 0, $line.Length) } finally { $stream.Dispose() }
        exit 0
    } catch { Start-Sleep -Milliseconds 50 }
}
exit 1
"""#

    static let registerCommands = [
        HvfGuestLinks.installCommand(handlerScript, name: "bv-open-file.ps1"),
        HvfGuestLinks.command(#"""
$ErrorActionPreference = 'Stop'
try {
  $handler = Join-Path $env:LOCALAPPDATA 'BridgeVM\bv-open-file.ps1'
  if (-not (Test-Path -LiteralPath $handler -PathType Leaf)) { throw "no handler at $handler" }
  $command = '"' + (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') + '" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $handler + '" "%1"'
  $user = [Microsoft.Win32.Registry]::CurrentUser
  foreach ($entry in @(@('Software\Classes\*\shell\BridgeVM.OpenOnMac', 'Open on Mac'), @('Software\Classes\*\shell\BridgeVM.OpenOnMac\command', $command))) {
    $key = $user.CreateSubKey($entry[0])
    try { $key.SetValue('', $entry[1]) } finally { $key.Close() }
  }
  'BVLINKS result=registered'
} catch { 'BVLINKS result=failed detail=' + (($_.Exception.Message -replace '\s+', ' ').Trim()) }
"""#),
    ]

    static let removeCommand = HvfGuestLinks.command(#"""
$ErrorActionPreference = 'Stop'
try {
  $user = [Microsoft.Win32.Registry]::CurrentUser
  $key = $user.OpenSubKey('Software\Classes\*\shell\BridgeVM.OpenOnMac')
  if ($null -eq $key) { 'BVLINKS result=absent' }
  else { $key.Close(); $user.DeleteSubKeyTree('Software\Classes\*\shell\BridgeVM.OpenOnMac'); 'BVLINKS result=removed' }
} catch { 'BVLINKS result=failed detail=' + (($_.Exception.Message -replace '\s+', ' ').Trim()) }
"""#)

    /// The path in a probe line logged now; nil for an earlier run.log read again, or a line that is not one.
    static func path(in line: String, now: Date, notBefore: Date = .distantPast) -> String? {
        let fields = line.trimmingCharacters(in: .newlines).dropFirst(linePrefix.count).split(separator: " ")
        guard line.hasPrefix(linePrefix), fields.count == 2, fields[0].hasPrefix("at="), let ms = Int64(fields[0].dropFirst(3)),
              ms >= Int64((notBefore.timeIntervalSince1970 * 1000).rounded(.down)),
              (-1...5).contains(now.timeIntervalSince1970 - Double(ms) / 1000),
              let data = Data(base64Encoded: String(fields[1])), let path = String(data: data, encoding: .utf8),
              isFilePath(path) else { return nil }
        return path
    }

    static func isFilePath(_ path: String) -> Bool {
        path.wholeMatch(of: #/[A-Za-z]:\\[^\x00-\x1f\x7f"<>|?*:\/]+/#) != nil
    }

    /// Documents, pictures, sound and video. Not a script, a program, an installer or a link to one.
    static func opensByItself(_ type: UTType) -> Bool {
        let refused: [UTType] = [.executable, .script, .application, .applicationExtension, .bundle, .html, .xml, .diskImage]
        let opened: [UTType] = [.image, .audiovisualContent, .pdf, .plainText, .rtf, .compositeContent, .spreadsheet, .presentation, .epub]
        return !refused.contains(where: type.conforms) && opened.contains(where: type.conforms)
    }

    /// The Mac's file for a path in the shared folder; nil outside it, or when a link there leads out.
    static func shared(_ path: String, guestDir: String?, hostDir: String?) -> URL? {
        guard let guestDir, let hostDir, !guestDir.isEmpty, !hostDir.isEmpty else { return nil }
        let folder = guestDir.hasSuffix("\\") ? guestDir : guestDir + "\\"
        guard path.lowercased().hasPrefix(folder.lowercased()) else { return nil }
        let parts = path.dropFirst(folder.count).split(separator: "\\").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return nil }
        let root = URL(fileURLWithPath: hostDir).resolvingSymlinksInPath()
        let file = parts.reduce(root) { $0.appendingPathComponent($1) }.resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/"), HvfWindowsSnapshotCommand.regularFile(file) else { return nil }
        return file
    }

    /// `name`, else `name 2`, `name 3`…, as Finder numbers copies. `taken`: files still on their way there.
    static func freeURL(_ name: String, in folder: URL, taken: Set<String> = []) -> URL {
        let plain = folder.appendingPathComponent(name)
        let ending = plain.pathExtension.isEmpty ? "" : "." + plain.pathExtension
        var url = plain, number = 2
        // A dangling link still occupies the name. Case-insensitive APFS also
        // equates e.g. Greek ς and σ for files that are still on their way.
        var info = stat()
        while lstat(url.path, &info) == 0 || taken.contains(where: { $0.caseInsensitiveCompare(url.path) == .orderedSame }) {
            // APFS allows 255 UTF-16 units. If the extension alone won't fit, number the whole name instead.
            let suffix = " \(number)", limit = 255 - suffix.utf16.count
            let ext = ending.utf16.count < limit ? ending : ""
            var stem = ext.isEmpty ? name : plain.deletingPathExtension().lastPathComponent
            while stem.utf16.count > limit - ext.utf16.count { stem.removeLast() }
            url = folder.appendingPathComponent(stem + suffix + ext)
            number += 1
        }
        return url
    }

    static func notOpened(_ name: String) -> String { "“\(name)” is in your Downloads folder. It wasn’t opened because Windows stopped or restarted." }
    /// Paths never asked for before Windows went away.
    static func dropped(_ paths: [String]) -> String {
        let name = paths.first?.split(separator: "\\").last ?? ""
        return (paths.count == 1 ? "“\(name)” wasn’t" : "\(paths.count) files weren’t")
            + " copied to your Mac because Windows stopped or restarted. When Windows is ready, choose Open on Mac again."
    }
    static func failed(_ name: String) -> String { "“\(name)” couldn’t be copied from Windows. Try again, or put it in the shared folder." }
}

extension HvfEngineSession {
    var guestFilesSetting: Bool? { config.libraryContext.flatMap { HvfHostSettingLiveSave.preview($0.config).openGuestFilesOnMac } }
    var guestFilesWanted: Bool { guestFilesSetting == true }

    /// At `BVAGENT SERVICE start` and when the setting changes. Turned off, the menu item goes once per app session.
    func applyGuestFilesSetting() {
        switch guestFilesSetting {
        case true?:
            guestFilesOffSent = false
            // The link setting has started the watch already when it is on.
            if HvfGuestFiles.registerCommands.allSatisfy({ sendCtl($0) }), !guestLinksWanted { _ = sendCtl(HvfGuestLinks.watchCommand) }
        case false?:
            if !guestFilesOffSent { guestFilesOffSent = sendCtl(HvfGuestFiles.removeCommand) }
        case nil:
            break
        }
    }

    /// The output of a registration command: a failure is said, as nothing would work.
    func guestFilesSetupReported(_ output: String, label: String) {
        guard HvfGuestFiles.registerCommands.contains(label), guestFilesWanted, HvfGuestLinks.setupFailure(in: output) != nil else { return }
        dragOutNotice = "Windows couldn’t add Open on Mac to its file menu. Restart Windows to try again."
    }

    /// A probe `BVAGENT OPENFILE` line, while the setting is on.
    func guestFileReported(_ line: String, now: Date = Date()) {
        guard guestFilesWanted, let path = HvfGuestFiles.path(in: line, now: now, notBefore: guestLinksNotBefore) else { return }
        // A one-way copy may hold a Windows edit that never reached the Mac.
        if !config.shareToWindowsOnly,
           let original = HvfGuestFiles.shared(path, guestDir: config.shareGuestDir, hostDir: config.shareHostDir) {
            return openGuestFile(original, copied: false)
        }
        guard guestFilesWaiting.count + dragOuts.count < HvfGuestFiles.mostWaiting else { return }
        guestFilesWaiting.append(path)
        fetchNextGuestFile()
    }

    /// One at a time, and not while a drag is being asked for: its answer comes back here. A pause keeps the files
    /// waiting, and its end comes back here too (`pause`).
    func fetchNextGuestFile() {
        guard dragOutAsked == nil, !pause.holdsInput, !guestFilesWaiting.isEmpty else { return }
        let path = guestFilesWaiting.removeFirst(), name = path.split(separator: "\\").last.map(String.init) ?? path
        let generation = guestFilesGeneration, boot = guestBoot
        askDragOut(path: path) { [weak self] offer in
            guard let self, self.guestFilesGeneration == generation, self.guestBoot == boot, self.guestFilesWanted else { return }
            guard let offer, let item = offer.items.first, !item.isFolder else {
                self.dragOutNotice = HvfGuestFiles.failed(name)
                return
            }
            let destination = HvfGuestFiles.freeURL(item.name, in: self.guestFilesFolder, taken: self.guestFilesComing)
            self.guestFilesComing.insert(destination.path)
            let earlier = self.dragOutNotice
            offer.deliver(item, to: destination) { error in
                self.guestFilesComing.remove(destination.path)
                guard self.guestFilesGeneration == generation, self.guestFilesWanted else { return }
                guard self.guestBoot == boot else {
                    // Saved after Windows went away: say where it is, but never open it or hide a newer notice.
                    if self.dragOutNotice == nil || self.dragOutNotice == earlier {
                        self.dragOutNotice = error == nil ? HvfGuestFiles.notOpened(destination.lastPathComponent) : HvfGuestFiles.failed(name)
                    }
                    return
                }
                if error == nil { self.openGuestFile(destination, copied: true) }
                else { self.dragOutNotice = HvfGuestFiles.failed(name) }
            }
        }
    }

    private func openGuestFile(_ url: URL, copied: Bool) {
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        let opened = HvfGuestFiles.opensByItself(type) && guestLinkOpener.open(url)
        if !opened { revealInFinder(url) }
        let name = url.lastPathComponent
        dragOutNotice = copied
            ? "“\(name)” is a copy in your Downloads folder. Changes you make to it stay on your Mac."
            : opened ? nil : "“\(name)” is in the shared folder. Open it from Finder."
    }

    /// As for links: it changes while Windows runs, and vm.json follows at the stop.
    func applyGuestFilesToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        let setting: Bool? = enabled || guestFilesSetting != nil ? enabled : nil
        let message = saveHostSetting("Open Windows files on Mac", publish: publish, live: applyGuestFilesSetting) {
            $0.openGuestFilesOnMac = setting
        }
        let wanted = guestFilesWanted
        if !wanted {
            guestFilesWaiting.removeAll()
            guestFilesGeneration = UUID()
        }
        return (wanted, message)
    }
}
