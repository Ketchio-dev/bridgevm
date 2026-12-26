import Foundation
import BridgeVMRuntimeIO
import SwiftUI

/// One-click install of a Microsoft-signed driver for the 1AF4:1050 virtio-gpu (`Driver`): the Red Hat
/// virtio-win display driver (viogpudo, Win11 ARM64), or viogpu3d for experimental 3D. Nothing is
/// bundled or pushed: on the user's action the guest downloads the pinned upstream archive itself,
/// refuses any other bytes, adds only the driver's files with pnputil and records one
/// `BVDRIVER result=<installed|staged|kept|failed> detail=<...>` line.
///
/// The guest agent runs one command at a time, and clipboard, shared folders and the display
/// applier wait behind it, so the install never runs inside an agent command: one short command
/// locks the driver's folder in `C:\ProgramData\BridgeVM` to SYSTEM and Administrators, a second
/// writes the installer there and starts it through Win32_Process.Create (no inherited agent
/// handles), then short polls read its result.
enum HvfDisplayDriverInstall {
    /// One pinned driver: the archive Windows downloads, the files taken from its `archiveFolder`
    /// (the INF first) and the service that shows it bound to the 1AF4:1050 device.
    struct Driver: Equatable {
        /// What the app calls it, the button that installs it and the download's size.
        let name: String
        let action: String
        let size: String
        let archiveURL: String
        let archiveBytes: Int
        let archiveSHA256: String
        let archiveFolder: String
        let files: [String]
        let service: String
        /// Its folder in `C:\ProgramData\BridgeVM`, and the kept download's name there.
        let folder: String
        let archiveName: String
        var inf: String { files[0] }
    }
    /// The app waits this long for one install, polling every `pollInterval`. The guest
    /// installer keeps going if the app stops waiting; a later click picks it up.
    static let installTimeout: TimeInterval = 15 * 60
    static let pollInterval: TimeInterval = 3

    enum Status: String { case installed, staged, kept, failed }

    struct Outcome: Equatable {
        let status: Status
        let detail: String
        var driver = Driver.viogpudo
        var interrupted = false

        /// `installed` binds now; `staged` sits in the driver store and binds on the next boot
        /// that has the 1AF4:1050 device. `kept` is in the driver store too, but Windows keeps the
        /// device's newer-dated driver (`detail` starts with its service), so the next start changes nothing.
        var takesEffect: Bool { status == .installed || status == .staged }
        /// viogpudo is kept behind viogpu3d, which only Remove 3D Driver undoes.
        var kept3D: Bool {
            status == .kept && driver == .viogpudo && detail.lowercased().hasPrefix(Driver.viogpu3d.service.lowercased() + ";")
        }

        /// The guest's `detail` for `installed` is `<device name> status=<PnP status>[; restart Windows
        /// to finish]`: the user gets what it means, not the device name and status token. A restart
        /// inside Windows cannot attach the display device (HvfDisplayDriverNotice.swift), so every
        /// message sends the user to a shutdown and a new start, as the notice's Restart Now does.
        var message: String {
            if interrupted { return detail }
            switch status {
            case .installed:
                var text = "Installed the \(driver.name)."
                // The 3D driver starts only on the 3D device, which the next start attaches.
                if driver == .viogpudo, let range = detail.range(of: "status="),
                   case let device = detail[range.upperBound...].prefix(while: { !$0.isWhitespace && $0 != ";" }),
                   !device.isEmpty, device != "OK" {
                    text += " Windows reports a problem with the display device. If the display doesn’t change, shut down Windows and start the VM again."
                } else if detail.contains("restart Windows to finish") {
                    text += " Shut down Windows and start the VM again to finish."
                }
                return text
            case .staged: return "Added the \(driver.name) to Windows."
            case .kept:
                if kept3D { return "Windows kept the 3D driver, so choose Remove 3D Driver to go back to the standard display driver." }
                return "Added the \(driver.name) to Windows, but Windows kept the display’s current driver."
            case .failed: return "Couldn’t install the \(driver.name). \(detail)"
            }
        }
    }

    /// What one launch or poll reply says.
    enum Progress: Equatable {
        /// `BVDRIVER ready` (the folder is locked; launch next), `BVDRIVER started` or
        /// `BVDRIVER running`: no result yet.
        case running
        /// The installer's result line, or why there is none.
        case finished(Outcome)
    }


    static func encodedPowerShell(_ script: String) -> String {
        let encoded = Data(script.utf16.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] }).base64EncodedString()
        return "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand \(encoded)"
    }

    static func progress(output: String, code: Int32, driver: Driver = .viogpudo) -> Progress {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let prefix = "BVDRIVER "
        guard let line = lines.last(where: { $0.hasPrefix(prefix) }) else {
            let tail = lines.last(where: { !$0.isEmpty }) ?? ""
            NSLog("Display driver install: no BVDRIVER result (exit %d): %@", code, tail)
            return .finished(Outcome(status: .failed,
                detail: "Windows didn’t answer" + (tail.isEmpty ? ", so try again when Windows is idle." : ": \(tail)"), driver: driver))
        }
        let rest = line.dropFirst(prefix.count)
        let token = String(rest.prefix { !$0.isWhitespace })
        if token == "ready" || token == "started" || token == "running" { return .running }
        guard token.hasPrefix("result="), let status = Status(rawValue: String(token.dropFirst("result=".count))) else {
            NSLog("Display driver install: unrecognized result: %@", line)
            return .finished(Outcome(status: .failed, detail: "Windows gave an answer this version of BridgeVM doesn’t know, so update BridgeVM and try again.", driver: driver))
        }
        var detail = rest.dropFirst(token.count).trimmingCharacters(in: .whitespaces)
        if detail.hasPrefix("detail=") { detail = String(detail.dropFirst("detail=".count)) }
        if status == .failed {
            NSLog("Display driver install failed in Windows: %@", detail)
            detail = driver.windowsFailure
        }
        return .finished(Outcome(status: status, detail: detail, driver: driver))
    }

    @MainActor static func agentReady(_ session: HvfEngineSession) -> Bool {
        guard session.serviceStarted, case .connected = session.connectionState else { return false }
        return true
    }

    @MainActor static func unavailableReason(_ session: HvfEngineSession) -> String? {
        if session.discardsChangesAtShutdown {
            return "Driver changes won’t survive shutdown. Copy important files outside the VM, then shut down Windows, turn off Discard changes at shutdown in Disk settings and start Windows again."
        }
        guard case .connected = session.connectionState else { return "Start Windows and wait for it to connect." }
        return session.serviceStarted ? nil : "Wait for Guest Tools to start in Windows."
    }

    /// Runs one agent command, waiting at most the given time for its reply.
    typealias Runner = @MainActor (String, TimeInterval) async -> (output: String, code: Int32)

    /// Locks the staging folder, launches the guest installer (or joins the running one), then
    /// polls until it reports, for at most `timeout`; a reply may take whatever is left of it.
    /// `clock` is the session's guestNow(), so a pause does not use up the budget.
    @MainActor static func install(_ driver: Driver = .viogpudo, runner: Runner, pollInterval: TimeInterval = pollInterval,
                                   timeout: TimeInterval = installTimeout,
                                   clock: @MainActor () -> Date = Date.init,
                                   current: @MainActor () -> Bool = { true }) async -> Outcome {
        let deadline = clock().addingTimeInterval(timeout)
        guard !Task.isCancelled, current() else { return driver.interrupted }
        var reply = await runner(driver.prepareCommand, timeout)
        guard !Task.isCancelled, current() else { return driver.interrupted }
        if progress(output: reply.output, code: reply.code, driver: driver) == .running {
            reply = await runner(driver.launchCommand, deadline.timeIntervalSince(clock()))
        }
        while true {
            guard !Task.isCancelled, current() else { return driver.interrupted }
            if case let .finished(outcome) = progress(output: reply.output, code: reply.code, driver: driver) { return outcome }
            guard deadline.timeIntervalSince(clock()) > pollInterval else { return driver.stillRunning() }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
            guard !Task.isCancelled, current() else { return driver.interrupted }
            reply = await runner(driver.pollCommand, deadline.timeIntervalSince(clock()))
        }
    }

    /// Runs the install and reports the outcome; `onInstalled` sees only the outcomes that take
    /// effect (installed or staged).
    @MainActor static func start(_ driver: Driver = .viogpudo, session: HvfEngineSession? = nil,
                                 runner: @escaping Runner, hardwareCursor: Bool = true,
                                 pollInterval: TimeInterval = pollInterval,
                                 clock: @escaping @MainActor () -> Date = Date.init,
                                 onInstalled: @escaping @MainActor (Outcome) -> Void,
                                 completion: @escaping @MainActor (Outcome) -> Void) {
        // Capture before dispatch: a fast Windows reset can reconnect between two commands.
        let boot = session?.guestBoot
        @MainActor func current() -> Bool {
            guard let session else { return true }
            return session.guestBoot == boot && unavailableReason(session) == nil
        }
        Task { @MainActor in
            let outcome = await install(driver, runner: runner, pollInterval: pollInterval, clock: clock, current: current)
            // A viogpudo update rewrites the INF's HWCursor=0 (HvfDisplayDriverHardwareCursor.swift),
            // which is what the VM's setting turned off wants.
            if outcome.status == .installed && hardwareCursor && driver == .viogpudo { _ = await runner(hardwareCursorCommand, 60) }
            guard !Task.isCancelled, current() else { return completion(driver.interrupted) }
            if outcome.takesEffect { onInstalled(outcome) }
            completion(outcome)
        }
    }

    /// The app's agent command path: shell normalization, one control-file line, the
    /// `BVAGENT CMD`/`END` reply, with the session's liveness (a `pgrep` on the disk path
    /// cannot see the owned runtime, whose helper gets its disk through the environment).
    @MainActor static func runInGuest(_ command: String, session: HvfEngineSession,
                                      timeout: TimeInterval) async -> (output: String, code: Int32) {
        let normalized: String
        switch HvfGuestCommand.normalizeShell(command) {
        case let .success(value): normalized = value
        case let .failure(error): return (error.message, -1)
        }
        guard agentReady(session) else { return (HvfAgentServiceGate.serviceNotStartedMessage, -1) }
        let boot = session.guestBoot
        let log = session.config.runLogURL
        let offset = TailOffsetReader.size(of: log) ?? 0
        let reader = HvfCommandReplyReader(command: normalized, offset: offset)
        guard session.sendCtl(normalized) else {
            NSLog("Guest command: couldn’t write to the control file %@", session.config.ctlFilePath)
            return ("BridgeVM couldn’t send the command to Windows. Try again in a moment.", -1)
        }
        let deadline = session.guestNow().addingTimeInterval(timeout)
        while session.guestNow() < deadline {
            guard !Task.isCancelled, session.guestBoot == boot else { return ("BridgeVM stopped waiting for Windows.", -1) }
            if let reply = reader.readReply(from: log) { return reply }
            guard agentReady(session) else { return ("Windows disconnected while the command was running.", -1) }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return ("Timed out waiting for the Windows command.", -1)
    }
}

extension HvfDisplayDriverInstall.Driver {
    static let viogpudo = Self(name: "display driver", action: "Install Driver", size: "about 95 MB",
        archiveURL: "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/upstream-virtio/attestation-virtio-win-prewhql-0.1-299.zip",
        archiveBytes: 94_849_704, archiveSHA256: "ff393c5338c35d1606a0108d2d818a29be48de373be7aac95b632aa5a46aead0",
        archiveFolder: "Win11/ARM64/", files: ["viogpudo.inf", "viogpudo.cat", "viogpudo.sys"],
        service: "VioGpuDod", folder: "display-driver", archiveName: "virtio-win.zip")

    /// viogpu3d v0.6 from the open-source viogpu-wddm project (BSD-2-Clause, provider Turing
    /// Software), signed through Microsoft's attestation: the ARM64X kernel driver and its Direct3D
    /// and Vulkan user-mode drivers, every file its INF copies.
    static let viogpu3d = Self(name: "3D driver", action: "Install 3D Driver", size: "about 2.7 MB",
        archiveURL: "https://github.com/utmapp/viogpu-wddm/releases/download/v0.6/viogpu3d-arm64x-signed.zip",
        archiveBytes: 2_784_710, archiveSHA256: "723131a1d0a8b7f01037b7efe3b6ac7b90f034734460885fba0edd7d8c75425f",
        archiveFolder: "drivers/viogpu3d/",
        files: ["viogpu3d.inf", "viogpu3d.cat", "viogpu3d.sys", "neptune_umd.dll", "neptune_umd_arm64.dll",
                "neptune_umd_ec.dll", "neptune_umd_x86.dll", "vulkan_virtio.dll", "vulkan_virtio_arm64.dll",
                "vulkan_virtio_ec.dll", "virtio_icd.json", "vgpusrv.exe", "viogpuap.exe"],
        service: "VioGpu3D", folder: "display-driver-3d", archiveName: "viogpu3d.zip")

    var interrupted: HvfDisplayDriverInstall.Outcome {
        .init(status: .failed, detail: "BridgeVM couldn’t confirm the installation. When Windows reconnects, choose \(action) again.",
              driver: self, interrupted: true)
    }

    func stillRunning() -> HvfDisplayDriverInstall.Outcome {
        .init(status: .failed, detail: "The installation hasn’t finished after 15 minutes. It may still be running in Windows. Choose \(action) again to keep waiting.", driver: self)
    }

    /// What the user sees for every failure the installer in Windows reports. Its own text is
    /// Windows' localized exception message or the installer's curl, pnputil and hash details,
    /// none of which says what to do, so it goes to the log only. Mostly the download failed.
    var windowsFailure: String { "Check that Windows can reach the internet, then choose \(action) again." }

    /// install.ps1, the installer (Windows PowerShell 5.1, ASCII), in the locked
    /// `C:\ProgramData\BridgeVM\<folder>` with `launch.token` (the current launch's random
    /// token), `running.lock` (the installer's PID while it runs), `result-<token>.txt` and the kept
    /// download (`archiveName`). Three modes:
    /// - `Launch` (an agent command) starts `Run` through Win32_Process.Create, which gives it no
    ///   agent handles, and returns at once: `BVDRIVER started`, or `BVDRIVER running` when an
    ///   install is already running (a second click joins it). A new launch first writes a new
    ///   token, which Run gets on its command line.
    /// - `Poll` (an agent command) prints this launch's result file, else `BVDRIVER running`, else
    ///   a failed result: the installer is gone without one. Only the result named for the token
    ///   counts, and a lock only while its PID is still Run with that token, so a restart, a killed
    ///   installer or a stale or foreign file never blocks the next install or answers for it.
    /// - `Run` downloads with Windows' own curl.exe. A stalled transfer (the VMM's NAT, real
    ///   networks) is cut after 20 s under 20 kB/s, and every attempt is a new curl run on the
    ///   kept partial file, so `-C -` resumes from its real length (curl's own `--retry` discards
    ///   a failed attempt's bytes); ten attempts in a row that add nothing end it.
    ///   fedorapeople.org answers browser-like agents with an HTML bot check, hence
    ///   `-A BridgeVM`. The length and hash pins refuse such a page or a truncated file before
    ///   anything is extracted; only a pin mismatch or a finished install deletes the archive.
    ///   The one result line appears whole (written aside, then renamed) before the lock goes.
    var script: String {
        let files = self.files.map { "'\($0)'" }.joined(separator: ", ")
        return #"""
        param([ValidateSet('Launch', 'Poll', 'Run')] [string]$Mode = 'Run', [string]$Token = '')
        $ErrorActionPreference = 'Stop'
        $dir = Join-Path $env:ProgramData 'BridgeVM\\#(folder)'
        $lock = Join-Path $dir 'running.lock'
        $tokenFile = Join-Path $dir 'launch.token'
        function Format-Result([string]$Result, [string]$Detail) { 'BVDRIVER result=' + $Result + ' detail=' + (($Detail -replace '\s+', ' ').Trim()) }
        if ($Mode -ne 'Run') {
          try {
            if (Test-Path -LiteralPath $tokenFile) { $Token = [IO.File]::ReadAllText($tokenFile) }
            $resultFile = Join-Path $dir ('result-' + $Token + '.txt')
            if ($Mode -eq 'Poll' -and $Token -and (Test-Path -LiteralPath $resultFile)) { [IO.File]::ReadAllText($resultFile); exit }
            $id = 0
            if (Test-Path -LiteralPath $lock) { $id = [IO.File]::ReadAllText($lock).Trim() -as [int] }
            $process = $null
            if ($id -gt 0 -and $Token) { $process = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId=' + $id) }
            if ($null -ne $process -and $process.CommandLine -like ('*\BridgeVM\\#(folder)\install.ps1" -Mode Run -Token ' + $Token)) {
              'BVDRIVER running pid=' + $id
            } elseif ($Mode -eq 'Poll') {
              Format-Result 'failed' 'the installer stopped without a result (did Windows restart?); install again'
            } else {
              Remove-Item -Path (Join-Path $dir 'result-*') -Force
              $Token = [guid]::NewGuid().ToString('N')
              [IO.File]::WriteAllText($tokenFile, $Token)
              $line = 'powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Mode Run -Token ' + $Token
              $started = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $line }
              if ($started.ReturnValue -ne 0) { throw ('Win32_Process.Create returned ' + $started.ReturnValue) }
              [IO.File]::WriteAllText($lock, [string]$started.ProcessId)
              'BVDRIVER started pid=' + $started.ProcessId
            }
          } catch { Format-Result 'failed' $_.Exception.Message }
          exit
        }
        $zip = Join-Path $dir '\#(archiveName)'
        $work = Join-Path $dir 'driver'
        $log = Join-Path $dir 'curl.log'
        function Get-ZipLength { if (Test-Path -LiteralPath $zip) { (Get-Item -LiteralPath $zip).Length } else { 0 } }
        try {
          if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
          New-Item -ItemType Directory -Path $work | Out-Null
          $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
          if (-not (Test-Path -LiteralPath $curl)) { throw 'curl.exe missing' }
          $misses = 0
          while ((Get-ZipLength) -lt \#(archiveBytes)) {
            $before = Get-ZipLength
            & $curl -sS -A BridgeVM --fail --location --speed-limit 20000 --speed-time 20 --connect-timeout 30 -C '-' --stderr $log -o $zip '\#(archiveURL)'
            $code = $LASTEXITCODE
            if ($code -eq 0) { break }
            if ((Get-ZipLength) -le $before) { $misses++ }
            if ($misses -ge 10) { throw ('curl.exe exit ' + $code + ': ' + (Get-Content -LiteralPath $log -Tail 1)) }
            Start-Sleep -Seconds 3
          }
          $length = Get-ZipLength
          if ($length -ne \#(archiveBytes)) {
            Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
            throw "download is $length bytes, expected \#(archiveBytes)"
          }
          $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
          if ($hash -ne '\#(archiveSHA256)') {
            Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
            throw "download SHA-256 $hash does not match the pinned \#(archiveSHA256)"
          }
          Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
          $archive = [IO.Compression.ZipFile]::OpenRead($zip)
          try {
            foreach ($name in \#(files)) {
              $entry = $archive.GetEntry('\#(archiveFolder)' + $name)
              if ($null -eq $entry) { throw "\#(archiveFolder)$name is missing from the archive" }
              [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $work $name), $true)
            }
          } finally { $archive.Dispose() }
          $output = & pnputil.exe /add-driver (Join-Path $work '\#(inf)') /install | Out-String
          $code = $LASTEXITCODE
          if (@(0, 259, 1641, 3010) -notcontains $code) { throw ('pnputil exit ' + $code + ': ' + $output) }
          $devices = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'PCI\VEN_1AF4&DEV_1050*' })
          $bound = @($devices | Where-Object { $_.Service -eq '\#(service)' })
          if ($devices.Count -eq 0) {
            $result = 'staged'
            $detail = 'no 1AF4:1050 device yet; it binds on the next boot with one'
          } elseif ($bound.Count -gt 0 -or $output -match 'installed on device') {
            $result = 'installed'
            $device = @($bound + $devices)[0]
            $detail = $device.FriendlyName + ' status=' + $device.Status
            if ($code -eq 3010) { $detail += '; restart Windows to finish' }
          } else {
            $result = 'kept'
            $detail = [string]$devices[0].Service + '; pnputil exit ' + $code
          }
          Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
        } catch {
          $result = 'failed'
          $detail = $_.Exception.Message
        } finally {
          Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        }
        $temp = Join-Path $dir ('result-' + $Token + '.tmp')
        [IO.File]::WriteAllText($temp, (Format-Result $result $detail))
        [IO.File]::Move($temp, (Join-Path $dir ('result-' + $Token + '.txt')))
        Remove-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue
        """#
    }

    /// The first agent command of every install. The agent runs elevated (bvagent-task.ps1:
    /// `-RunLevel Highest`), ordinary users may create folders in ProgramData and own what they
    /// create, so before anything is written `C:\ProgramData\BridgeVM` and the driver's folder in it
    /// must be writable only by SYSTEM (S-1-5-18) and Administrators (S-1-5-32-544), owned
    /// by Administrators, with nothing inherited. SIDs, not names: Windows ships localized.
    /// A folder already in exactly that state is reused (it keeps the partial download). Any other
    /// folder is renamed aside whole and a new one is created with the locked descriptor, so no
    /// one else can write to it at any moment; neither step follows a junction, whereas relocking
    /// or deleting in place would act through one that another user swaps in. A reparse point, or
    /// a folder that does not read back locked, is refused. Prints `BVDRIVER ready` or one failed
    /// result line.
    var prepareCommand: String { HvfDisplayDriverInstall.encodedPowerShell(#"""
        $ErrorActionPreference = 'Stop'
        try {
          $root = Join-Path $env:ProgramData 'BridgeVM'
          $sid = [Security.Principal.SecurityIdentifier]
          $locked = New-Object Security.AccessControl.DirectorySecurity
          $locked.SetSecurityDescriptorSddlForm('O:S-1-5-32-544D:PAI(A;OICI;FA;;;S-1-5-18)(A;OICI;FA;;;S-1-5-32-544)')
          function Test-ReparsePoint([string]$Path) { [bool]([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) }
          function Test-Locked([string]$Path) {
            $acl = Get-Acl -LiteralPath $Path
            $aces = $acl.GetAccessRules($true, $true, $sid) | ForEach-Object { '{0} {1} {2} {3} {4}' -f $_.IdentityReference, $_.AccessControlType, $_.FileSystemRights, $_.InheritanceFlags, $_.IsInherited }
            $acl.AreAccessRulesProtected -and $acl.GetOwner($sid).Value -eq 'S-1-5-32-544' -and (@($aces | Sort-Object) -join '; ') -eq 'S-1-5-18 Allow FullControl ContainerInherit, ObjectInherit False; S-1-5-32-544 Allow FullControl ContainerInherit, ObjectInherit False'
          }
          foreach ($path in $root, (Join-Path $root '\#(folder)')) {
            if (Test-Path -LiteralPath $path) {
              if (Test-ReparsePoint $path) { throw "$path is a reparse point (a junction or link); remove it and install again" }
              if (-not (Test-Locked $path)) { [IO.Directory]::Move($path, $path + '.unlocked-' + [guid]::NewGuid().ToString('N')) }
            }
            [void][IO.Directory]::CreateDirectory($path, $locked)
            if ((Test-ReparsePoint $path) -or -not (Test-Locked $path)) { throw "$path could not be locked to SYSTEM and Administrators" }
          }
          'BVDRIVER ready'
        } catch { 'BVDRIVER result=failed detail=' + (($_.Exception.Message -replace '\s+', ' ').Trim()) }
        """#) }

    /// Writes install.ps1 into the folder `prepareCommand` has just locked (only SYSTEM and
    /// Administrators can change it since) and runs its Launch mode. One agent line under cmd.exe's
    /// 8,191-character limit (see HvfClipboardPasteCommandLimit): cmd's `set` carries the script
    /// as base64 of its raw DEFLATE (RFC 1951) bytes, which has no cmd.exe special characters and
    /// leaves room for viogpu3d's thirteen file names, and `-EncodedCommand` (UTF-16LE base64) needs
    /// no quoting. The locking is its own command because it does not fit in this line next to the script.
    var launchCommand: String {
        "set BVDRIVER_INSTALLER=\(installerPayload)&& "
            + HvfDisplayDriverInstall.encodedPowerShell(#"""
            $ErrorActionPreference = 'Stop'
            $file = Join-Path $env:ProgramData 'BridgeVM\\#(folder)\install.ps1'
            $bytes = [Convert]::FromBase64String($env:BVDRIVER_INSTALLER)
            $inflate = New-Object IO.Compression.DeflateStream((New-Object IO.MemoryStream(, $bytes)), ([IO.Compression.CompressionMode]::Decompress))
            $out = [IO.File]::Create($file)
            try { $inflate.CopyTo($out) } finally { $out.Dispose() }
            & $file -Mode Launch
            """#)
    }

    /// `script`'s UTF-8 bytes, raw DEFLATE (Apple's `zlib` is RFC 1951 without a header, what .NET's
    /// DeflateStream reads), base64.
    var installerPayload: String {
        // Compressing bytes in memory has no failure a valid script can hit.
        guard let deflated = try? (Data(script.utf8) as NSData).compressed(using: .zlib) else {
            preconditionFailure("DEFLATE of the installer script failed")
        }
        return (deflated as Data).base64EncodedString()
    }

    var pollCommand: String {
        HvfDisplayDriverInstall.encodedPowerShell(#"& (Join-Path $env:ProgramData 'BridgeVM\\#(folder)\install.ps1') -Mode Poll"#)
    }
}

/// The per-VM `virtioDisplayDriverInstalled` flag, which attaches the 2D virtio-gpu from the next
/// start, and the 3D choice (`experimental3DAllowed`) that installing or removing the 3D driver makes.
/// They are saved like the other per-VM settings, through `saveLibraryPreference`, which refuses
/// while the VM runs (a running VM keeps the launch it was admitted with). The install always runs
/// in a running guest, so the change waits on that runtime session, which
/// saves it when it marks the VM stopped, whether or not the VM's view is open.
@MainActor
enum HvfDisplayDriverFlag {
    /// What a VM's vm.json gets at the stop: the 2D driver flag, the 3D choice, or both.
    struct Pending: Codable, Equatable, Sendable {
        var displayDriver = false
        var use3D: Bool?
    }

    /// This runtime session's change, or the one a suspended Windows left in vm.json.
    private static func waiting(_ session: HvfEngineSession) -> Pending {
        session.pendingDisplayDriver ?? session.config.libraryContext?.config.waitingDisplayDriver ?? Pending()
    }

    /// For an installed or staged outcome: saves now if the VM is stopped, otherwise once it is.
    @discardableResult
    static func record(_ session: HvfEngineSession,
                       publish: @escaping HvfEngineSession.RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> String? {
        guard session.persistsLibraryPreferences else { return nil }
        // Dismissing the install offer does not dismiss the next action after installation.
        session.displayDriverNoticeDismissed = false
        session.displayDriverRestartRequired = true
        var change = waiting(session)
        change.displayDriver = true
        session.pendingDisplayDriver = change
        return saveIfStopped(session, publish: publish)
    }

    /// After the 3D driver is installed (on) or removed (off): 3D graphics follows from the next start.
    @discardableResult
    static func record3D(_ use3D: Bool, _ session: HvfEngineSession,
                         publish: @escaping HvfEngineSession.RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> String? {
        guard session.persistsLibraryPreferences else { return nil }
        var change = waiting(session)
        change.use3D = use3D
        session.pendingDisplayDriver = change
        return saveIfStopped(session, publish: publish)
    }

    /// The user's own 3D choice in Settings replaces one still waiting here. The 2D driver flag keeps waiting.
    static func drop3D(_ session: HvfEngineSession) {
        guard var change = session.pendingDisplayDriver, change.use3D != nil else { return }
        change.use3D = nil
        session.pendingDisplayDriver = change.displayDriver ? change : nil
        if !change.displayDriver { session.displayDriverFlagMessage = nil }
    }

    /// Nil while the VM runs or once the change is in vm.json; otherwise why the save failed, which the session also
    /// keeps for the VM's view. A suspended Windows needs its old display device, so vm.json keeps the change aside
    /// (`waitingDisplayDriver`) until the next full stop, even if BridgeVM quits first.
    @discardableResult
    static func saveIfStopped(_ session: HvfEngineSession,
                              publish: @escaping HvfEngineSession.RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> String? {
        guard session.persistsLibraryPreferences, session.libraryPreferencesEditable else { return nil }
        let change = waiting(session), suspended = session.isSuspended
        guard change != Pending() else { return nil }
        var message = session.saveLibraryPreference(change.displayDriver ? "Display driver" : "3D graphics", publish: publish) {
            $0.waitingDisplayDriver = suspended ? change : nil
            // Older builds could stage drivers before suspending a temporary Windows disk.
            if suspended || session.discardsChangesAtShutdown { return }
            if change.displayDriver { $0.virtioDisplayDriverInstalled = true }
            if let use3D = change.use3D { $0.experimental3DAllowed = use3D }
        }
        if message == nil { session.pendingDisplayDriver = nil }
        // The Settings button may not be on screen at shutdown. Also show a refused save on the
        // stopped VM, and clear only our own warning when reopening Display retries the save.
        if change.displayDriver {
            if let reason = message, let saved = session.config.libraryContext?.config,
               saved.virtioDisplayDriverInstalled != true, saved.waitingDisplayDriver?.displayDriver != true {
                message = "Display driver activation wasn’t saved. \(reason) Reopen Display in Settings before quitting to retry."
            }
            if message != nil || session.displayDriverRestartNote == session.displayDriverFlagMessage {
                session.displayDriverRestartNote = message
            }
        }
        if session.displayDriverFlagMessage != message { session.displayDriverFlagMessage = message }
        return message
    }
}

/// The VM view's display driver action, enabled only while the guest agent is ready.
struct HvfDisplayDriverInstallButton: View {
    @ObservedObject var session: HvfEngineSession
    let onInstalled: @MainActor (HvfDisplayDriverInstall.Outcome) -> Void
    var compact = false
    @State private var installing = false
    @State var outcome: HvfDisplayDriverInstall.Outcome? = nil
    @State private var removing = false
    @State private var removal: HvfGraphics3DDriverRemoval.Outcome?

    private var title: String {
        let installed = session.config.libraryContext?.config.virtioDisplayDriverInstalled == true
        return installed ? "Reinstall Display Driver" : "Install Display Driver"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: install) {
                if compact { Text(installing ? "Installing…" : "Install Driver") }
                else { Label(title, systemImage: "arrow.down.circle") }
            }
            .disabled(installing || HvfDisplayDriverInstall.unavailableReason(session) != nil)
            .accessibilityLabel(installing ? "Installing display driver" : compact ? "Install Driver" : title)
            .accessibilityIdentifier("bridgevm.runtime.display-driver.install")
            .help("Windows downloads the Microsoft-signed display driver from Red Hat (about 95 MB), checks that it’s the expected file, and installs it.")
            if !installing, !compact, let reason = HvfDisplayDriverInstall.unavailableReason(session) {
                Text(reason).font(.caption).foregroundColor(.secondary)
            }
            if installing && !compact {
                Text("Windows is downloading and installing the display driver (about 95 MB). You can keep using the VM.")
                    .font(.caption).foregroundColor(.secondary)
            } else if let outcome, !compact || !outcome.takesEffect {
                Text(outcome.message)
                    .font(.caption).foregroundColor(outcome.takesEffect ? .green : .orange)
                    .textSelection(.enabled)
                if outcome.takesEffect && session.persistsLibraryPreferences && session.displayDriverFlagMessage == nil {
                    Text("The new display will be available the next time you start this VM.")
                        .font(.caption).foregroundColor(.secondary)
                }
                // The message names this button, in every build: Settings shows the 3D controls only with the 3D stack.
                if outcome.kept3D {
                    Button(removing ? "Removing…" : "Remove 3D Driver", action: remove3D)
                        .disabled(removing || HvfDisplayDriverInstall.unavailableReason(session) != nil)
                        .accessibilityIdentifier("bridgevm.runtime.display-driver.remove-3d")
                        .help(HvfGraphics3DSetting.removeHelp)
                    if let removal {
                        Text(removal.message).font(.caption).foregroundColor(removal.confirmed ? .green : .orange)
                    }
                }
            }
            if let message = session.displayDriverFlagMessage {
                Text(message).font(.caption).foregroundColor(.orange)
            }
        }
        // The session saves the flag when the VM stops; this retries a save that failed then.
        .onAppear { HvfDisplayDriverFlag.saveIfStopped(session) }
    }

    private func install() {
        installing = true
        outcome = nil
        removal = nil
        let session = session
        HvfDisplayDriverInstall.start(session: session, runner: { await HvfDisplayDriverInstall.runInGuest($0, session: session, timeout: $1) },
                                      hardwareCursor: session.guestHardwareCursorWanted,
                                      clock: { session.guestNow() }, onInstalled: onInstalled) { result in
            installing = false
            outcome = result
        }
    }

    private func remove3D() {
        removing = true
        removal = nil
        let session = session
        Task { @MainActor in
            removal = await HvfGraphics3DDriverRemoval.run(session)
            removing = false
        }
    }
}
