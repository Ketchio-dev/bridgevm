import Foundation
import XCTest
@testable import BridgeVMControl

private let driver = HvfDisplayDriverInstall.Driver.viogpudo

final class HvfDisplayDriverInstallScriptTests: XCTestCase {
    private typealias Install = HvfDisplayDriverInstall
    private let powershell = "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "

    private func decodeUTF16(_ base64: Substring) -> String? {
        Data(base64Encoded: String(base64)).flatMap { String(data: $0, encoding: .utf16LittleEndian) }
    }

    private func decodedPrepare() throws -> String {
        XCTAssertTrue(driver.prepareCommand.hasPrefix(powershell))
        return try XCTUnwrap(decodeUTF16(driver.prepareCommand.dropFirst(powershell.count)))
    }

    /// Prepare locks the folders, the launch line writes install.ps1 and runs its Launch mode, the
    /// poll line runs Poll: three agent lines, each within cmd.exe's limit.
    func testPrepareLaunchAndPollAreEachOneAgentLineThatFitsCmd() throws {
        for command in [driver.prepareCommand, driver.launchCommand, driver.pollCommand] {
            XCTAssertEqual(try HvfGuestCommand.normalizeShell(command).get(), command)
            XCTAssertTrue(command.utf8.count <= HvfClipboardPaste.maximumCommandCharacters, "\(command.utf8.count)")
            // Base64 and the fixed wrapper only: nothing cmd.exe would expand, quote or redirect.
            XCTAssertFalse(command.contains(where: { "\"%^|<>".contains($0) }))
        }
        let parts = driver.launchCommand.components(separatedBy: "&& ")
        XCTAssertEqual(parts.count, 2)
        let set = "set BVDRIVER_INSTALLER="
        XCTAssertTrue(parts[0].hasPrefix(set))
        let deflated = try XCTUnwrap(Data(base64Encoded: String(parts[0].dropFirst(set.count))))
        let script = try (deflated as NSData).decompressed(using: .zlib) as Data
        XCTAssertEqual(String(data: script, encoding: .utf8), driver.script)
        XCTAssertTrue(parts[1].hasPrefix(powershell))
        // No folder creation here: the folder is the one prepare has just locked.
        XCTAssertEqual(decodeUTF16(parts[1].dropFirst(powershell.count)), """
            $ErrorActionPreference = 'Stop'
            $file = Join-Path $env:ProgramData 'BridgeVM\\display-driver\\install.ps1'
            $bytes = [Convert]::FromBase64String($env:BVDRIVER_INSTALLER)
            $inflate = New-Object IO.Compression.DeflateStream((New-Object IO.MemoryStream(, $bytes)), ([IO.Compression.CompressionMode]::Decompress))
            $out = [IO.File]::Create($file)
            try { $inflate.CopyTo($out) } finally { $out.Dispose() }
            & $file -Mode Launch
            """)
        XCTAssertTrue(driver.pollCommand.hasPrefix(powershell))
        XCTAssertEqual(decodeUTF16(driver.pollCommand.dropFirst(powershell.count)),
                       "& (Join-Path $env:ProgramData 'BridgeVM\\display-driver\\install.ps1') -Mode Poll")
        // Windows PowerShell 5.1 reads a BOM-less script in the ANSI code page.
        XCTAssertTrue(driver.script.unicodeScalars.allSatisfy(\.isASCII))
        XCTAssertTrue(try decodedPrepare().unicodeScalars.allSatisfy(\.isASCII))
    }

    /// Both folders end up owned by Administrators with full control for SYSTEM and Administrators
    /// only and nothing inherited, set and checked by SID (localized Windows has other names).
    func testPrepareLocksBothFoldersBySID() throws {
        let prepare = try decodedPrepare()
        XCTAssertTrue(prepare.contains("$root = Join-Path $env:ProgramData 'BridgeVM'"))
        XCTAssertTrue(prepare.contains("foreach ($path in $root, (Join-Path $root 'display-driver')) {"))
        XCTAssertTrue(prepare.contains("$locked.SetSecurityDescriptorSddlForm('O:S-1-5-32-544D:PAI(A;OICI;FA;;;S-1-5-18)(A;OICI;FA;;;S-1-5-32-544)')"))
        // Created with that descriptor: there is no moment when anyone else may write to it.
        XCTAssertTrue(prepare.contains("[void][IO.Directory]::CreateDirectory($path, $locked)"))
        // Read back by SID: owner, no inheritance, exactly the two full-control entries.
        XCTAssertTrue(prepare.contains("$acl.GetAccessRules($true, $true, $sid)"))
        XCTAssertTrue(prepare.contains("$acl.AreAccessRulesProtected -and $acl.GetOwner($sid).Value -eq 'S-1-5-32-544' -and (@($aces | Sort-Object) -join '; ') -eq 'S-1-5-18 Allow FullControl ContainerInherit, ObjectInherit False; S-1-5-32-544 Allow FullControl ContainerInherit, ObjectInherit False'"))
        for name in ["BUILTIN", "NT AUTHORITY", "NTAccount", "icacls"] { XCTAssertFalse(prepare.contains(name), name) }
        // An unlocked folder is renamed aside whole, never relocked or emptied in place (either
        // would act through a junction someone swaps in); a locked one is kept with its download.
        XCTAssertTrue(prepare.contains("if (-not (Test-Locked $path)) { [IO.Directory]::Move($path, $path + '.unlocked-' + [guid]::NewGuid().ToString('N')) }"))
        for call in ["Set-Acl", "Remove-Item", "Directory]::Delete"] { XCTAssertFalse(prepare.contains(call), call) }
        XCTAssertTrue(prepare.hasSuffix("""
              'BVDRIVER ready'
            } catch { 'BVDRIVER result=failed detail=' + (($_.Exception.Message -replace '\\s+', ' ').Trim()) }
            """))
    }

    /// A junction or link at either folder, or a folder that does not read back locked, ends the
    /// install with one failed result line before anything is written.
    func testPrepareRefusesAReparsePointOrAnUnverifiedLock() throws {
        let prepare = try decodedPrepare()
        // GetAttributes reports the link itself, never its target.
        XCTAssertTrue(prepare.contains("function Test-ReparsePoint([string]$Path) { [bool]([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) }"))
        let refuse = "if (Test-ReparsePoint $path) { throw \"$path is a reparse point"
        let verify = "if ((Test-ReparsePoint $path) -or -not (Test-Locked $path)) { throw \"$path could not be locked to SYSTEM and Administrators\" }"
        let order = [refuse, "[IO.Directory]::Move(", "[IO.Directory]::CreateDirectory(", verify, "'BVDRIVER ready'"]
        let positions = try order.map { try XCTUnwrap(prepare.range(of: $0), $0).lowerBound }
        XCTAssertEqual(positions, positions.sorted())
        XCTAssertTrue(prepare.hasPrefix("$ErrorActionPreference = 'Stop'\ntry {\n"))
        // The app sends the launch only after `ready`; a refusal is the install's outcome.
        XCTAssertEqual(HvfDisplayDriverInstall.progress(output: "BVDRIVER ready\r\n", code: 0), .running)
        XCTAssertEqual(HvfDisplayDriverInstall.progress(
            output: "BVDRIVER result=failed detail=C:\\ProgramData\\BridgeVM is a reparse point (a junction or link); remove it and install again", code: 0),
            .finished(.init(status: .failed, detail: HvfDisplayDriverInstall.Driver.viogpudo.windowsFailure)))
    }

    /// Each launch writes a new random token before it starts Run; a result counts only under that
    /// token's name and a lock only while its PID runs that token, so a stale or foreign
    /// result or lock is ignored.
    func testResultAndLockCountOnlyForThisLaunchsToken() throws {
        let script = driver.script
        XCTAssertTrue(script.hasPrefix("param([ValidateSet('Launch', 'Poll', 'Run')] [string]$Mode = 'Run', [string]$Token = '')\n"))
        XCTAssertTrue(script.contains("if (Test-Path -LiteralPath $tokenFile) { $Token = [IO.File]::ReadAllText($tokenFile) }\n    $resultFile = Join-Path $dir ('result-' + $Token + '.txt')"))
        XCTAssertTrue(script.contains("if ($Mode -eq 'Poll' -and $Token -and (Test-Path -LiteralPath $resultFile)) { [IO.File]::ReadAllText($resultFile); exit }"))
        XCTAssertTrue(script.contains("if ($id -gt 0 -and $Token) { $process = Get-CimInstance"))
        XCTAssertTrue(script.contains("$process.CommandLine -like ('*\\BridgeVM\\display-driver\\install.ps1\" -Mode Run -Token ' + $Token)"))
        let launch = ["Remove-Item -Path (Join-Path $dir 'result-*') -Force", "$Token = [guid]::NewGuid().ToString('N')",
                      "[IO.File]::WriteAllText($tokenFile, $Token)", "'\" -Mode Run -Token ' + $Token\n", "Invoke-CimMethod"]
        let positions = try launch.map { try XCTUnwrap(script.range(of: $0), $0).lowerBound }
        XCTAssertEqual(positions, positions.sorted())
        XCTAssertFalse(script.contains("result.txt")) // the unbound name an earlier version wrote
    }

    func testLaunchStartsTheInstallerDetachedUnlessOneIsRunning() throws {
        let script = driver.script
        XCTAssertTrue(script.contains("$dir = Join-Path $env:ProgramData 'BridgeVM\\display-driver'"))
        // The lock's PID counts only while it is still this launch's Run; a stale lock is ignored.
        XCTAssertTrue(script.contains("-Mode Run -Token ' + $Token)) {\n      'BVDRIVER running pid=' + $id\n    } elseif"))
        XCTAssertTrue(script.contains("$line = 'powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"' + $PSCommandPath + '\" -Mode Run -Token ' + $Token"))
        XCTAssertTrue(script.contains("Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $line }"))
        XCTAssertFalse(script.contains("Start-Process")) // it would inherit the agent's output pipe
        let order = ["if ($null -ne $process", "Remove-Item -Path (Join-Path $dir 'result-*') -Force", "Invoke-CimMethod",
                     "[IO.File]::WriteAllText($lock, [string]$started.ProcessId)", "'BVDRIVER started pid='", "exit\n}\n$zip ="]
        let positions = try order.map { try XCTUnwrap(script.range(of: $0), $0).lowerBound }
        XCTAssertEqual(positions, positions.sorted())
    }

    func testPollPrintsTheResultFileElseRunningElseAFailure() {
        let script = driver.script
        XCTAssertTrue(script.contains("if ($Mode -eq 'Poll' -and $Token -and (Test-Path -LiteralPath $resultFile)) { [IO.File]::ReadAllText($resultFile); exit }"))
        XCTAssertTrue(script.contains("} elseif ($Mode -eq 'Poll') {\n      Format-Result 'failed' 'the installer stopped without a result"))
    }

    func testRunResumesTheKeptPartialFileWithAFreshCurlRunPerAttempt() throws {
        let script = driver.script
        XCTAssertTrue(script.contains("$zip = Join-Path $dir 'virtio-win.zip'"))
        XCTAssertTrue(script.contains("$curl = Join-Path $env:SystemRoot 'System32\\curl.exe'"))
        XCTAssertTrue(script.contains("while ((Get-ZipLength) -lt 94849704) {\n    $before = Get-ZipLength\n    & $curl -sS -A BridgeVM --fail --location --speed-limit 20000 --speed-time 20 --connect-timeout 30 -C '-' --stderr $log -o $zip 'https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/upstream-virtio/attestation-virtio-win-prewhql-0.1-299.zip'\n"))
        XCTAssertFalse(script.contains("--retry")) // curl's own retry discards the failed attempt's bytes
        XCTAssertTrue(script.contains("if ((Get-ZipLength) -le $before) { $misses++ }"))
        XCTAssertTrue(script.contains("if ($misses -ge 10) { throw ('curl.exe exit '"))
        XCTAssertFalse(script.contains("Invoke-WebRequest"))
        // The partial file outlives failed attempts: only a pin mismatch or a finished install deletes it.
        XCTAssertEqual(script.components(separatedBy: "Remove-Item -LiteralPath $zip ").count - 1, 3)
        XCTAssertFalse(script.contains("Remove-Item -LiteralPath $dir"))
        let curl = try XCTUnwrap(script.range(of: "& $curl")).lowerBound
        XCTAssertLessThan(curl, try XCTUnwrap(script.range(of: "Remove-Item -LiteralPath $zip ")).lowerBound)
    }

    func testRunChecksBothPinsBeforeExtractingOrInstalling() throws {
        let script = driver.script
        XCTAssertTrue(script.contains("if ($length -ne 94849704) {"))
        XCTAssertTrue(script.contains("(Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash"))
        XCTAssertTrue(script.contains("if ($hash -ne 'ff393c5338c35d1606a0108d2d818a29be48de373be7aac95b632aa5a46aead0') {"))
        let length = try XCTUnwrap(script.range(of: "if ($length -ne")).lowerBound
        let hash = try XCTUnwrap(script.range(of: "if ($hash -ne")).lowerBound
        XCTAssertLessThan(try XCTUnwrap(script.range(of: "while ((Get-ZipLength)")).lowerBound, length)
        XCTAssertLessThan(length, hash)
        XCTAssertLessThan(hash, try XCTUnwrap(script.range(of: "OpenRead")).lowerBound)
        XCTAssertLessThan(hash, try XCTUnwrap(script.range(of: "pnputil.exe")).lowerBound)
    }

    func testRunExtractsOnlyTheThreeDriverFilesAndInstallsThem() {
        let script = driver.script
        XCTAssertTrue(script.contains("foreach ($name in 'viogpudo.inf', 'viogpudo.cat', 'viogpudo.sys') {"))
        XCTAssertTrue(script.contains("$archive.GetEntry('Win11/ARM64/' + $name)"))
        XCTAssertEqual(script.components(separatedBy: "ExtractToFile(").count - 1, 1)
        XCTAssertFalse(script.contains("ExtractToDirectory"))
        XCTAssertFalse(script.contains("Expand-Archive"))
        XCTAssertTrue(script.contains("pnputil.exe /add-driver (Join-Path $work 'viogpudo.inf') /install"))
    }

    func testRunWritesOneWholeResultLineThenDropsTheLock() {
        let script = driver.script
        XCTAssertEqual(script.components(separatedBy: "'BVDRIVER result='").count - 1, 1)
        XCTAssertTrue(script.hasSuffix("""
            $temp = Join-Path $dir ('result-' + $Token + '.tmp')
            [IO.File]::WriteAllText($temp, (Format-Result $result $detail))
            [IO.File]::Move($temp, (Join-Path $dir ('result-' + $Token + '.txt')))
            Remove-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue
            """))
        for result in ["'installed'", "'staged'", "'kept'", "'failed'"] {
            XCTAssertTrue(script.contains("$result = \(result)"), result)
        }
        XCTAssertTrue(script.contains("$_.InstanceId -like 'PCI\\VEN_1AF4&DEV_1050*'"))
    }
}

/// What the installer reports once pnputil has added the package: the script's own lines from
/// pnputil on, run under PowerShell 7 with pnputil and Get-PnpDevice stubbed, in the three cases a
/// Windows guest showed (PR #1218 live check).
final class HvfDisplayDriverInstallBindingTests: XCTestCase {
    private static let pwsh = ["/opt/homebrew/bin/pwsh", "/usr/local/bin/pwsh", "/usr/bin/pwsh"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    /// `present` are the 1AF4:1050 devices Get-PnpDevice -PresentOnly lists (service, status); without
    /// -PresentOnly it also lists a phantom instance, as on a boot without the device.
    private func resultLine(_ driver: HvfDisplayDriverInstall.Driver, pnputilExit: Int, pnputilOutput: String,
                            present: [(service: String, status: String)]) throws -> String {
        try XCTSkipIf(Self.pwsh == nil, "PowerShell 7 is not installed")
        let script = driver.script
        let start = try XCTUnwrap(script.range(of: "  $output = & pnputil.exe /add-driver")).lowerBound
        let end = try XCTUnwrap(script.range(of: "  Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue\n} catch {")).lowerBound
        let formatResult = try XCTUnwrap(script.split(separator: "\n").first { $0.hasPrefix("function Format-Result") })
        func device(_ service: String, _ status: String, _ instance: Int) -> String {
            "[pscustomobject]@{ InstanceId = 'PCI\\VEN_1AF4&DEV_1050&SUBSYS_11001AF4&REV_01\\3&\(instance)'; Service = '\(service)'; FriendlyName = 'Red Hat VirtIO GPU'; Status = '\(status)' }"
        }
        let listed = present.enumerated().map { device($0.element.service, $0.element.status, $0.offset) }
        let harness = """
            \(formatResult)
            $work = '/tmp'
            function pnputil.exe { $global:LASTEXITCODE = \(pnputilExit); '\(pnputilOutput)' }
            function Get-PnpDevice { [CmdletBinding()] param([switch]$PresentOnly)
              @(\(listed.joined(separator: ", ")))
              if (-not $PresentOnly) { \(device("", "Unknown", 9)) }
            }
            try {
            \(script[start..<end])
            } catch {
              $result = 'failed'
              $detail = $_.Exception.Message
            }
            Format-Result $result $detail
            """
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bvdriver-bind-\(UUID().uuidString).ps1")
        defer { try? FileManager.default.removeItem(at: file) }
        try harness.write(to: file, atomically: true, encoding: .utf8)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: Self.pwsh ?? "")
        process.arguments = ["-NoLogo", "-NoProfile", "-NonInteractive", "-File", file.path]
        process.standardOutput = pipe; process.standardError = pipe
        try process.run(); process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return output.split(whereSeparator: \.isNewline).last { $0.hasPrefix("BVDRIVER ") }.map(String.init) ?? output
    }

    /// A newer-dated driver already on the device (viogpu3d v0.6 is 11/17/2026, viogpudo 04/17/2026)
    /// keeps it: pnputil exits 259 with the package staged. That is not a failed download.
    func testAPackageWindowsKeepsBehindAnotherDriverIsReportedAsKept() throws {
        XCTAssertEqual(try resultLine(.viogpudo, pnputilExit: 259, pnputilOutput: "Driver package added successfully.",
                                      present: [("VioGpu3D", "Error")]),
                       "BVDRIVER result=kept detail=VioGpu3D; pnputil exit 259")
    }

    /// On a boot without the device pnputil may still say it installed on the phantom instance.
    func testWithoutAPresentDeviceThePackageIsStagedEvenIfPnputilNamesAPhantom() throws {
        XCTAssertEqual(try resultLine(.viogpu3d, pnputilExit: 0,
                                      pnputilOutput: "Driver package installed on device: PCI\\VEN_1AF4&DEV_1050\\3&9", present: []),
                       "BVDRIVER result=staged detail=no 1AF4:1050 device yet; it binds on the next boot with one")
    }

    func testADeviceThatTakesTheDriverIsInstalled() throws {
        XCTAssertEqual(try resultLine(.viogpudo, pnputilExit: 0, pnputilOutput: "Driver package installed on device: PCI\\VEN_1AF4&DEV_1050\\3&0",
                                      present: [("VioGpuDod", "OK")]),
                       "BVDRIVER result=installed detail=Red Hat VirtIO GPU status=OK")
        XCTAssertEqual(try resultLine(.viogpu3d, pnputilExit: 0, pnputilOutput: "Driver package installed on device: PCI\\VEN_1AF4&DEV_1050\\3&0",
                                      present: [("VioGpu3D", "Error")]),
                       "BVDRIVER result=installed detail=Red Hat VirtIO GPU status=Error")
    }
}

final class HvfDisplayDriverInstallProgressTests: XCTestCase {
    private func progress(_ output: String, code: Int32 = 0) -> HvfDisplayDriverInstall.Progress {
        HvfDisplayDriverInstall.progress(output: output, code: code)
    }

    private func outcome(_ output: String, code: Int32 = 0,
                         driver: HvfDisplayDriverInstall.Driver = .viogpudo) -> HvfDisplayDriverInstall.Outcome? {
        guard case let .finished(outcome) = HvfDisplayDriverInstall.progress(output: output, code: code, driver: driver) else { return nil }
        return outcome
    }

    func testStartedOrRunningMeansPollAgain() {
        XCTAssertEqual(progress("BVDRIVER ready"), .running) // folders locked: launch next
        XCTAssertEqual(progress("BVDRIVER started pid=4242\r\n"), .running) // just launched, no result yet
        XCTAssertEqual(progress("BVDRIVER running pid=4242"), .running) // a later poll, or a second click
    }

    func testParsesTheResultLines() {
        let installed = outcome("BVDRIVER result=installed detail=Red Hat VirtIO GPU DOD controller status=OK\r\n")
        XCTAssertEqual(installed, .init(status: .installed, detail: "Red Hat VirtIO GPU DOD controller status=OK"))
        XCTAssertEqual(installed?.takesEffect, true)
        XCTAssertEqual(installed?.message, "Installed the display driver.", "no device name or status token")
        XCTAssertEqual(outcome("BVDRIVER result=installed detail=Red Hat VirtIO GPU DOD controller status=OK; restart Windows to finish")?.message,
                       "Installed the display driver. Shut down Windows and start the VM again to finish.")
        XCTAssertEqual(outcome("BVDRIVER result=installed detail=Red Hat VirtIO GPU DOD controller status=Error")?.message,
                       "Installed the display driver. Windows reports a problem with the display device. If the display doesn’t change, shut down Windows and start the VM again.")

        // The 3D driver cannot start on the 2D device it is installed on: that is no problem to report.
        XCTAssertEqual(outcome("BVDRIVER result=installed detail=Red Hat VirtIO GPU 3D controller status=Error", driver: .viogpu3d)?.message,
                       "Installed the 3D driver.")

        let staged = outcome("BVDRIVER result=staged detail=no 1AF4:1050 device yet; it binds on the next boot with one")
        XCTAssertEqual(staged?.status, .staged)
        XCTAssertEqual(staged?.takesEffect, true)
        XCTAssertEqual(staged?.message, "Added the display driver to Windows.")

        // viogpudo behind the newer-dated 3D driver: no restart helps, Remove 3D Driver does.
        let kept = outcome("BVDRIVER result=kept detail=VioGpu3D; pnputil exit 259")
        XCTAssertEqual(kept?.status, .kept)
        XCTAssertEqual(kept?.takesEffect, false)
        XCTAssertEqual(kept?.message,
                       "Windows kept the 3D driver, so choose Remove 3D Driver to go back to the standard display driver.")
        XCTAssertFalse(kept?.message.contains("internet") ?? true)
        XCTAssertEqual(outcome("BVDRIVER result=kept detail=SomeGpu; pnputil exit 259")?.message,
                       "Added the display driver to Windows, but Windows kept the display’s current driver.")

        let failed = outcome("BVDRIVER result=failed detail=download SHA-256 00AA does not match the pinned ff39")
        XCTAssertEqual(failed?.status, .failed)
        XCTAssertEqual(failed?.takesEffect, false)
        // The installer's detail (or Windows' localized exception text) stays in the log.
        XCTAssertEqual(failed?.message,
                       "Couldn’t install the display driver. Check that Windows can reach the internet, then choose Install Driver again.")
    }

    func testMissingOrUnknownLineIsAFailure() {
        let silent = outcome("", code: 0)
        XCTAssertEqual(silent?.status, .failed)
        XCTAssertEqual(silent?.message, "Couldn’t install the display driver. Windows didn’t answer, so try again when Windows is idle.")

        let refused = outcome(HvfAgentServiceGate.serviceNotStartedMessage, code: -1)
        XCTAssertEqual(refused?.status, .failed)
        XCTAssertFalse(refused?.detail.contains("exit -1") ?? true, "the exit code and protocol name stay in the log")
        XCTAssertEqual(refused?.detail, "Windows didn’t answer: \(HvfAgentServiceGate.serviceNotStartedMessage)")

        XCTAssertEqual(outcome("BVDRIVER result=maybe detail=x")?.status, .failed)
        XCTAssertFalse(outcome("BVDRIVER result=maybe detail=x")?.message.contains("BVDRIVER") ?? true)
        XCTAssertEqual(outcome("BVDRIVER pending")?.status, .failed)
        XCTAssertEqual(outcome("BVDRIVER result=failed detail=Zugriff verweigert"), .init(status: .failed, detail: HvfDisplayDriverInstall.Driver.viogpudo.windowsFailure))
    }
}

@MainActor
final class HvfDisplayDriverInstallSessionTests: XCTestCase {
    private typealias Install = HvfDisplayDriverInstall

    func testActionIsDisabledWhileTheAgentIsNotReady() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let session = fixture.session
        XCTAssertFalse(Install.agentReady(session))
        session.connectionState = .booting
        session.serviceStarted = true
        XCTAssertFalse(Install.agentReady(session))
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = false
        XCTAssertFalse(Install.agentReady(session))
        session.serviceStarted = true
        XCTAssertTrue(Install.agentReady(session))
        session.connectionState = .stopping
        XCTAssertFalse(Install.agentReady(session))
    }

    func testRunnerRefusesWithoutWritingWhenTheAgentIsNotReady() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let reply = await Install.runInGuest(driver.launchCommand, session: fixture.session, timeout: 1)
        XCTAssertEqual(reply.code, -1)
        XCTAssertEqual(reply.output, HvfAgentServiceGate.serviceNotStartedMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.control.path))
    }

    /// The launch returns at once; each poll is its own short agent command, so other agent
    /// work runs between them.
    func testInstallLaunchesThenPollsWithShortCommandsUntilTheResult() async {
        var sent: [String] = [], replies = ["BVDRIVER ready", "BVDRIVER started pid=7", "BVDRIVER running pid=7",
                                           "BVDRIVER result=installed detail=Red Hat VirtIO GPU DOD controller status=OK"]
        let outcome = await Install.install(runner: { command, timeout in
            sent.append(command)
            XCTAssertTrue(timeout <= 30, "\(timeout)")
            return (replies.removeFirst(), 0)
        }, pollInterval: 0.01, timeout: 30)
        XCTAssertEqual(sent, [driver.prepareCommand, driver.launchCommand, driver.pollCommand, driver.pollCommand])
        XCTAssertEqual(outcome, .init(status: .installed, detail: "Red Hat VirtIO GPU DOD controller status=OK"))
    }

    func testCancelledWaitDoesNotLaunchOrAcceptAnotherReply() async {
        var sent = 0
        let outcome = await Task { @MainActor in
            await Install.install(runner: { _, _ in
                sent += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return (sent == 1 ? "BVDRIVER ready" : "BVDRIVER result=staged", 0)
            })
        }.value
        XCTAssertEqual(sent, 1)
        XCTAssertFalse(outcome.takesEffect)
    }

    func testInstallStopsWaitingAtItsBound() async {
        var polls = 0
        let outcome = await Install.install(runner: { command, _ in
            if command == driver.pollCommand { polls += 1 }
            return ("BVDRIVER running pid=7", 0)
        }, pollInterval: 0.02, timeout: 0.3)
        XCTAssertEqual(outcome, Install.Driver.viogpudo.stillRunning())
        XCTAssertFalse(outcome.takesEffect)
        XCTAssertGreaterThan(polls, 1)
    }

    func testInstallGoesThroughTheSessionControlFileAndFramedReplies() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.session.serviceStarted = true
        fixture.session.connectionState = .connected(host: "guest")
        try "BVAGENT SERVICE start t=1\n".write(to: fixture.log, atomically: true, encoding: .utf8)
        var outcome: Install.Outcome?
        Task { @MainActor in
            outcome = await Install.install(runner: { await Install.runInGuest($0, session: fixture.session, timeout: $1) },
                                            pollInterval: 0.01, timeout: 20)
        }
        try await fixture.reply(to: driver.prepareCommand, with: "BVDRIVER ready", line: 1)
        try await fixture.reply(to: driver.launchCommand, with: "BVDRIVER started pid=7", line: 2)
        try await fixture.reply(to: driver.pollCommand, with: "BVDRIVER result=staged detail=Pilote préparé · 화면", line: 3)
        let deadline = Date().addingTimeInterval(10)
        while outcome == nil, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(outcome, .init(status: .staged, detail: "Pilote préparé · 화면"))
    }

    func testFailedOutcomeDoesNotReachOnInstalled() async {
        var installed = 0
        var sent: [String] = []
        let outcome = await withCheckedContinuation { (done: CheckedContinuation<Install.Outcome, Never>) in
            Install.start(
                runner: { command, _ in
                    sent.append(command)
                    return (command == driver.prepareCommand ? "BVDRIVER ready" : "BVDRIVER result=failed detail=pnputil exit 5", 0)
                },
                onInstalled: { _ in installed += 1 }
            ) { done.resume(returning: $0) }
        }
        XCTAssertEqual(sent, [driver.prepareCommand, driver.launchCommand])
        XCTAssertEqual(outcome.status, .failed)
        XCTAssertEqual(installed, 0)
    }

    /// A refused prepare (junction, foreign or unverifiable folder) is the outcome: nothing is
    /// written or launched.
    func testARefusedPrepareStopsBeforeTheLaunch() async {
        var sent: [String] = []
        let refusal = "C:\\ProgramData\\BridgeVM\\display-driver could not be locked to SYSTEM and Administrators"
        let outcome = await Install.install(runner: { command, _ in
            sent.append(command)
            return ("BVDRIVER result=failed detail=\(refusal)\r\n", 0)
        }, pollInterval: 0.01, timeout: 30)
        XCTAssertEqual(sent, [driver.prepareCommand])
        XCTAssertEqual(outcome, .init(status: .failed, detail: Install.Driver.viogpudo.windowsFailure))
    }

    private struct Fixture {
        let root: URL
        let control: URL
        let log: URL
        let session: HvfEngineSession

        @MainActor init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("display-driver-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            control = root.appendingPathComponent("agent.ctl")
            log = root.appendingPathComponent("run.log")
            let config = HvfEngineConfig(targetDiskPath: "synthetic-disk", uefiVarsPath: "synthetic-vars",
                evidenceDir: root.path, watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: false,
                shareHostDir: nil, shareGuestDir: nil, virtioNet: false, virtioGpu3d: false,
                nvmeBufferedIO: false, ctlFilePath: control.path)
            session = HvfEngineSession(config: config, repoRoot: root) { _ in false }
        }

        /// Waits for the control file's `line`th line to be `command`, then appends the agent's framed reply.
        func reply(to command: String, with body: String, line: Int) async throws {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                let lines = ((try? String(contentsOf: control, encoding: .utf8)) ?? "").split(separator: "\n")
                if lines.count >= line {
                    XCTAssertEqual(String(lines[line - 1]), command)
                    let handle = try FileHandle(forWritingTo: log)
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data("BVAGENT CMD \(command) exit=0\n\(body)\nBVAGENT END \(command)\n".utf8))
                    try handle.close()
                    return
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTFail("no control line \(line)")
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}

@MainActor
final class HvfDisplayDriverFlagTests: XCTestCase {
    /// Installed and staged save the per-VM flag through the normal vm.json path when the session
    /// marks the VM stopped (the install itself runs in a running guest), with no view involved:
    /// the user may have selected another VM before Windows shut down. Kept and failed never save it.
    func testInstalledOrStagedOutcomeIsSavedWhenTheSessionStopsAndFailedIsNot() async throws {
        for (status, expected) in [("installed", true), ("staged", true), ("kept", false), ("failed", false)] {
            let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
            defer { fixture.clean() }
            let saved = fixture.config("windows-\(status)"); fixture.save(saved)
            let library = fixture.library(probe: probe)
            let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
            session.connectionState = .connected(host: "guest")
            let outcome = await withCheckedContinuation { (done: CheckedContinuation<HvfDisplayDriverInstall.Outcome, Never>) in
                HvfDisplayDriverInstall.start(runner: { _, _ in ("BVDRIVER result=\(status) detail=x", 0) },
                                              onInstalled: { _ in HvfDisplayDriverFlag.record(session) }) { done.resume(returning: $0) }
            }
            XCTAssertEqual(outcome.status.rawValue, status)
            XCTAssertNil(library.latestConfiguration(for: saved).virtioDisplayDriverInstalled, "\(status): not while running")

            session.markStopped()
            let latest = library.latestConfiguration(for: saved)
            XCTAssertEqual(latest.virtioDisplayDriverInstalled == true, expected, status)
            XCTAssertEqual(try XCTUnwrap(HvfEngineConfig.libraryVM(latest, rootURL: library.rootURL)).virtioGpu2d, expected, status)
            // Rebound in place: this session's next start attaches the device, with no re-registration warning.
            XCTAssertEqual(session.config.virtioGpu2d, expected, status)
            XCTAssertTrue(library.hvfRuntimeDetailSession(for: latest) === session, status)
            XCTAssertNil(library.operationError, status)
            XCTAssertNil(session.displayDriverFlagMessage, status)
            XCTAssertNil(session.pendingDisplayDriver, status)
        }
    }

    func testTemporaryWindowsCannotScheduleDriverActivationOrAnAutomaticShutdown() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config("temporary-driver")
        saved.rollbackEnabled = true
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = true
        XCTAssertTrue(HvfDisplayDriverInstall.agentReady(session), "Disc and data disk commands still use the agent")
        XCTAssertNil(session.displayDriverNotice)
        XCTAssertTrue(HvfDisplayDriverInstall.unavailableReason(session)?.contains("Discard changes at shutdown") == true)
        var sent = 0
        for driver in [HvfDisplayDriverInstall.Driver.viogpudo, .viogpu3d] {
            let outcome = await withCheckedContinuation { (done: CheckedContinuation<HvfDisplayDriverInstall.Outcome, Never>) in
                HvfDisplayDriverInstall.start(driver, session: session, runner: { _, _ in
                    sent += 1
                    return ("BVDRIVER result=staged detail=ok", 0)
                }, onInstalled: { _ in XCTFail("A temporary driver can’t activate at next start") }) { done.resume(returning: $0) }
            }
            XCTAssertFalse(outcome.takesEffect)
        }
        let removal = await HvfGraphics3DDriverRemoval.run(session) { _, _ in
            sent += 1
            return ("BVDRIVER result=removed detail=ok", 0)
        }
        XCTAssertFalse(removal.confirmed)
        XCTAssertEqual(sent, 0)
        session.markStopped()
        XCTAssertNil(library.latestConfiguration(for: saved).experimental3DAllowed)
        XCTAssertTrue(session.applyRollbackToggle(false) == (false, nil))
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = true
        XCTAssertEqual(session.displayDriverNotice, .install)
        XCTAssertNil(HvfDisplayDriverInstall.unavailableReason(session))
    }

    func testDriverStagedOnAnOlderBuildsTemporaryDiskDoesNotSurviveShutdown() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        var saved = fixture.config("resumed-driver")
        saved.rollbackEnabled = true
        saved.waitingDisplayDriver = .init(displayDriver: true, use3D: true)
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = true
        XCTAssertNil(session.displayDriverNotice, "Restart Now would discard saved files")
        session.markStopped()
        let latest = library.latestConfiguration(for: saved)
        XCTAssertNil(latest.waitingDisplayDriver)
        XCTAssertNil(latest.virtioDisplayDriverInstalled)
        XCTAssertNil(latest.experimental3DAllowed)
    }

    func testChangingDiscardModeSettlesTheDriverOnTheDiskWhereItWasInstalled() throws {
        for temporary in [false, true] {
            let fixture = try HvfRuntimeSessionStoreFixture()
            defer { fixture.clean() }
            var saved = fixture.config("driver-save")
            if temporary {
                saved.rollbackEnabled = true
                saved.waitingDisplayDriver = .init(displayDriver: true)
            }
            fixture.save(saved)
            let library = fixture.library(probe: HvfClipboardSyncProbe())
            let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
            if !temporary {
                session.connectionState = .connected(host: "guest")
                HvfDisplayDriverFlag.record(session)
                session.connectionState = .stopped
            }
            XCTAssertNotNil(HvfDisplayDriverFlag.saveIfStopped(session) { _, _ in .notPublished(CocoaError(.fileWriteOutOfSpace)) })
            let refused = session.applyRollbackToggle(!temporary) { _, _ in .notPublished(CocoaError(.fileWriteOutOfSpace)) }
            XCTAssertEqual(refused.isOn, temporary)
            XCTAssertNotNil(refused.message)
            XCTAssertTrue(session.applyRollbackToggle(!temporary) == (!temporary, nil))
            session.markStopped()
            let latest = library.latestConfiguration(for: saved)
            XCTAssertNil(latest.waitingDisplayDriver)
            XCTAssertEqual(latest.virtioDisplayDriverInstalled == true, !temporary)
        }
    }

    func testReplyFromBeforeRestartOrShutdownCannotEnableTheNextBoot() async throws {
        for (driver, stopped) in [(HvfDisplayDriverInstall.Driver.viogpudo, false), (.viogpudo, true), (.viogpu3d, false), (.viogpu3d, true)] {
            let fixture = try HvfRuntimeSessionStoreFixture()
            defer { fixture.clean() }
            let saved = fixture.config("driver-stale-\(driver.service)-\(stopped)"); fixture.save(saved)
            let library = fixture.library(probe: HvfClipboardSyncProbe())
            let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
            session.connectionState = .connected(host: "guest")
            session.serviceStarted = true
            var calls = 0
            let outcome = await withCheckedContinuation { (done: CheckedContinuation<HvfDisplayDriverInstall.Outcome, Never>) in
                HvfDisplayDriverInstall.start(driver, session: session, runner: { _, _ in
                    calls += 1
                    if calls == 1 { return ("BVDRIVER ready", 0) }
                    if stopped { session.markStopped() } else {
                        session.guestBootChanged()
                        session.serviceStarted = true
                    }
                    return ("BVDRIVER result=installed detail=status=OK", 0)
                }, onInstalled: { _ in
                    if driver == .viogpudo { HvfDisplayDriverFlag.record(session) }
                    else { HvfDisplayDriverFlag.record3D(true, session) }
                }) { done.resume(returning: $0) }
            }
            XCTAssertFalse(outcome.takesEffect, driver.name)
            XCTAssertTrue(outcome.message.contains("couldn’t confirm"))
            XCTAssertEqual(calls, 2, "No cursor command on another boot")
            XCTAssertFalse(session.displayDriverRestartRequired)
            session.markStopped()
            XCTAssertNil(library.latestConfiguration(for: saved).virtioDisplayDriverInstalled)
            XCTAssertNil(library.latestConfiguration(for: saved).experimental3DAllowed)
        }
    }

    func testGuestRestartKeepsTheRestartNoticeUntilPowerOffAndRelaunch() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config("display-cycle"); fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = true
        HvfDisplayDriverFlag.record(session)
        session.guestBootChanged()
        session.serviceStarted = true
        XCTAssertEqual(session.displayDriverNotice, .restart)
        XCTAssertFalse(session.config.virtioGpu2d)
        session.markStopped()
        let reopened = fixture.library(probe: HvfClipboardSyncProbe())
        let later = try XCTUnwrap(reopened.hvfRuntimeDetailSession(for: reopened.latestConfiguration(for: saved)))
        XCTAssertTrue(later.config.virtioGpu2d)
        later.connectionState = .connected(host: "guest")
        later.serviceStarted = true
        XCTAssertNil(later.displayDriverNotice)
    }

    func testFailedActivationCannotFollowAReusedSlug() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config("reused-driver"); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let original = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        original.connectionState = .connected(host: "guest")
        HvfDisplayDriverFlag.record(original)
        HvfDisplayDriverFlag.record3D(true, original)
        probe.running = true
        original.markStopped()
        XCTAssertNotNil(original.displayDriverFlagMessage)
        probe.running = false
        try fixture.removeRegistration(saved)
        library.reload()

        var replacement = saved
        replacement.bundlePath = fixture.root.appendingPathComponent("new-bundle").path
        replacement.waitingDisplayDriver = .init(use3D: false)
        fixture.save(replacement)
        library.reload()
        let later = try XCTUnwrap(library.hvfRuntimeDetailSession(for: replacement))
        XCTAssertFalse(later === original)
        later.markStopped()
        let latest = library.latestConfiguration(for: replacement)
        XCTAssertNil(latest.virtioDisplayDriverInstalled)
        XCTAssertEqual(latest.experimental3DAllowed, false, "Only this VM’s saved suspend choice applies")
        XCTAssertNil(latest.waitingDisplayDriver)
    }

    func testARefusedSaveStaysPendingForTheNextStop() throws {
        let fixture = try HvfRuntimeSessionStoreFixture(), probe = HvfClipboardSyncProbe()
        defer { fixture.clean() }
        let saved = fixture.config("windows-refused"); fixture.save(saved)
        let library = fixture.library(probe: probe)
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.connectionState = .connected(host: "guest")
        XCTAssertNil(HvfDisplayDriverFlag.record(session))

        probe.running = true // another process still holds the VM's disk
        session.markStopped()
        XCTAssertNil(library.latestConfiguration(for: saved).virtioDisplayDriverInstalled)
        XCTAssertEqual(session.pendingDisplayDriver, .init(displayDriver: true))
        XCTAssertTrue(try XCTUnwrap(session.runtimeFailureText).contains("Display"))
        XCTAssertEqual(session.runtimeFailureText, session.displayDriverFlagMessage)
        let reopened = fixture.library(probe: HvfClipboardSyncProbe())
        XCTAssertNil(reopened.latestConfiguration(for: saved).virtioDisplayDriverInstalled)

        probe.running = false
        session.markStopped()
        XCTAssertEqual(library.latestConfiguration(for: saved).virtioDisplayDriverInstalled, true)
        XCTAssertNil(session.runtimeFailureText)
        XCTAssertNil(session.displayDriverFlagMessage)
        XCTAssertNil(session.pendingDisplayDriver)
    }
}
