# Install the VirtIO serial and network drivers, which an imported Windows usually lacks, and the agent.
$ErrorActionPreference = 'Stop'
function Test-GuestToolsSerialDevice([scriptblock]$Query = { Get-PnpDevice -PresentOnly }) {
    return @(& $Query | Where-Object { $_.InstanceId -match '^PCI\\VEN_1AF4&DEV_(1043|1003)(&|\\)' -and $_.Status -eq 'OK' }).Count -gt 0
}
# The drive has no drivers folder when the Mac was offline and the agent had run in this Windows before.
function Get-ToolsDrivers([string]$Source) {
    $folder = Join-Path $Source 'drivers'
    if (Test-Path -LiteralPath $folder) { Get-ChildItem -Path (Join-Path $folder '*\*.inf') }
}
function Assert-ToolsFolder([string]$Path) {
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unsafe installation folder' }
    $acl = Get-Acl -LiteralPath $Path
    $sid = [Security.Principal.SecurityIdentifier]
    # Windows Modules Installer is privileged like SYSTEM; its inherited Program Files ACE is safe below that folder too.
    $trusted = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    if ($acl.GetOwner($sid).Value -notin $trusted) { throw 'Unsafe folder owner' }
    foreach ($rule in $acl.GetAccessRules($true, $true, $sid)) {
        if (($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
        if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin $trusted -and ($rule.FileSystemRights -band 0xD0156)) { throw 'Writable installation folder' }
    }
}
function New-ToolsFolder([string]$Path) {
    [void][IO.Directory]::CreateDirectory($Path)
    $acl = Get-Acl -LiteralPath $Path
    $acl.SetSecurityDescriptorSddlForm('O:S-1-5-32-544D:PAI(A;OICI;FA;;;S-1-5-18)(A;OICI;FA;;;S-1-5-32-544)(A;OICI;0x1200a9;;;S-1-5-32-545)')
    Set-Acl -LiteralPath $Path -AclObject $acl
    Assert-ToolsFolder $Path
}
function Copy-ToolsFile([string]$Source, [string]$Destination) {
    $file = [IO.File]::Open($Destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try { $bytes = [IO.File]::ReadAllBytes($Source); $file.Write($bytes, 0, $bytes.Length) } finally { $file.Dispose() }
    $acl = Get-Acl -LiteralPath $Destination
    $acl.SetSecurityDescriptorSddlForm('O:S-1-5-32-544', 'Owner')
    Set-Acl -LiteralPath $Destination -AclObject $acl
}
# Antivirus or a closing agent can hold a file for a moment.
function Invoke-ToolsRetry([scriptblock]$Action) {
    for ($attempt = 1; ; $attempt++) {
        try { & $Action; return } catch { if ($attempt -ge 20) { throw }; Start-Sleep -Milliseconds 500 }
    }
}
function Remove-ToolsFolder([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    Assert-ToolsFolder $Path
    Invoke-ToolsRetry {
        foreach ($item in @(Get-ChildItem -LiteralPath $Path -Force)) {
            if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and -not $item.PSIsContainer) { $item.Attributes = 'Normal' }
        }
        # Deletes a link inside the folder, never what the link points to.
        [IO.Directory]::Delete($Path, $true)
    }
}
# Stops the agent task and what is left of this folder's agent. No other PowerShell process is touched.
function Stop-ToolsAgent([string]$Folder) {
    Stop-ScheduledTask -TaskName 'BridgeVM Guest Agent' -ErrorAction SilentlyContinue
    $agent = Join-Path $Folder 'bvagent.ps1'
    foreach ($process in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'")) {
        if ($process.ProcessId -eq $PID) { continue }
        # The first -File is the script that runs; the path may also appear in another script's arguments.
        if ([string]$process.CommandLine -notmatch '\s-f(?:ile)?\s+(?:"([^"]+)"|(\S+))') { continue }
        if (([string]$Matches[1] + [string]$Matches[2]) -ne $agent) { continue }
        Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
        Wait-Process -Id $process.ProcessId -Timeout 5 -ErrorAction SilentlyContinue
    }
}
function Assert-ToolsFiles([string]$Source, [string]$Directory, [string[]]$Files) {
    Assert-ToolsFolder $Directory
    if (@(Get-ChildItem -LiteralPath $Directory -Force).Count -ne $Files.Count) { throw 'Unexpected tools files' }
    foreach ($name in $Files) {
        $destination = Join-Path $Directory $name
        Assert-ToolsFolder $destination
        if ((Get-FileHash -LiteralPath (Join-Path $Source $name)).Hash -cne (Get-FileHash -LiteralPath $destination).Hash) { throw 'Unexpected tools files' }
    }
}
# Keeps an identical copy and replaces a damaged or older one. The new copy is complete and checked
# before the old one moves aside to GuestTools.old.
function Install-ToolsFiles([string]$Source, [string]$Staging, [string]$Target) {
    $files = @('bvagent.ps1', 'bvagent-input.ps1', 'bvagent-unicode-input.cs', 'bvagent-key-input.cs', 'bvagent-pointer-input.cs', 'bvagent-text-packets.cs', 'bvagent-text-packets-arm64.dll', 'bvagent-window-inventory.ps1', 'bv-window-inventory.cs', 'bvagent-task.ps1', 'bvagent-update.ps1')
    $old = $Target + '.old'
    # An earlier run stopped between its two moves: put the old copy back, then go on as usual.
    if (-not (Test-Path -LiteralPath $Target) -and (Test-Path -LiteralPath $old)) {
        Assert-ToolsFolder $old
        Invoke-ToolsRetry { [IO.Directory]::Move($old, $Target) }
    }
    $existing = Test-Path -LiteralPath $Target
    $identical = $false
    if ($existing) {
        Assert-ToolsFolder $Target
        try { Assert-ToolsFiles $Source $Target $files; $identical = $true } catch { }
    }
    if (-not $identical) {
        Remove-ToolsFolder $Staging
        Remove-ToolsFolder $old
        New-ToolsFolder $Staging
        foreach ($name in $files) { Copy-ToolsFile (Join-Path $Source $name) (Join-Path $Staging $name) }
        Assert-ToolsFiles $Source $Staging $files
        $moved = $false
        try {
            if ($existing) {
                # The task starts the agent again every minute, so each attempt stops it first.
                Invoke-ToolsRetry { Stop-ToolsAgent $Target; [IO.Directory]::Move($Target, $old) }
                $moved = $true
            }
            Invoke-ToolsRetry { [IO.Directory]::Move($Staging, $Target) }
        } catch {
            if ($moved) { Invoke-ToolsRetry { [IO.Directory]::Move($old, $Target) } }
            if ($existing) { Start-ScheduledTask -TaskName 'BridgeVM Guest Agent' -ErrorAction SilentlyContinue }
            throw
        }
        # An old agent started just before the move would keep the new one from running.
        if ($existing) { Stop-ToolsAgent $Target }
    }
    # The tools are in place: a leftover that cannot go now goes on the next run.
    foreach ($leftover in @($Staging, $old)) { try { Remove-ToolsFolder $leftover } catch { } }
}
# Declining Windows' administrator prompt (UAC) fails Start-Process -Verb RunAs with
# ERROR_CANCELLED (1223), wrapped or not; it said the install failed, as for any error.
function Get-InstallFailureText($exception) {
    for ($cause = $exception; $null -ne $cause; $cause = $cause.InnerException) {
        if ($cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -eq 1223) {
            return 'Guest Tools needs administrator approval. Run install.cmd again and choose Yes when Windows asks.'
        }
    }
    return 'Guest Tools could not be installed. Close this window and run install.cmd again.'
}
try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        $args = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"'
        $child = Start-Process powershell.exe -ArgumentList $args -Verb RunAs -Wait -PassThru
        exit $child.ExitCode
    }
    Write-Host 'Installing drivers...'
    $notes = @()
    foreach ($inf in @(Get-ToolsDrivers $PSScriptRoot)) {
        & pnputil.exe /add-driver $inf.FullName /install | Out-Null
        # 259: Windows already has this driver or a newer one. 1641 and 3010: installed, after a restart.
        if ($LASTEXITCODE -in 1641, 3010) { $notes += 'Restart Windows to finish installing the drivers.' }
        elseif ($LASTEXITCODE -notin 0, 259) { $notes += "Windows could not install the $($inf.Directory.Name) driver (error $LASTEXITCODE)." }
    }
    $notes | Select-Object -Unique | Write-Host
    for ($i = 0; $i -lt 20 -and -not (Test-GuestToolsSerialDevice); $i++) { Start-Sleep 1 }
    if (-not (Test-GuestToolsSerialDevice)) {
        Write-Host 'The VirtIO Serial Driver did not start. Restart Windows, then run install.cmd again.'
        Read-Host 'Press Enter to close'
        exit 1
    }
    $user = (Get-CimInstance Win32_ComputerSystem).UserName
    if ([string]::IsNullOrWhiteSpace($user)) { throw 'No interactive user' }
    Assert-ToolsFolder $env:ProgramFiles
    $root = Join-Path $env:ProgramFiles 'BridgeVM'
    if (-not (Test-Path -LiteralPath $root)) { New-ToolsFolder $root }
    Assert-ToolsFolder $root
    $target = Join-Path $root 'GuestTools'
    Install-ToolsFiles $PSScriptRoot (Join-Path $root 'GuestTools.new') $target
    . (Join-Path $target 'bvagent-task.ps1')
    Register-ScheduledTask -TaskName 'BridgeVM Guest Agent' -Xml (Get-GuestAgentTaskXml $user (Join-Path $target 'bvagent.ps1')) -Force | Out-Null
    Start-ScheduledTask -TaskName 'BridgeVM Guest Agent'
    if ($notes) {
        Write-Host 'Guest Tools is installed.'
        Read-Host 'Press Enter to close'
    } else {
        Write-Host 'Guest Tools is installed. This window closes in a few seconds.'
        Start-Sleep -Seconds 3
    }
} catch {
    try {
        $detail = ($_.Exception.GetType().FullName + ': ' + $_.Exception.Message + ' line=' + $_.InvocationInfo.ScriptLineNumber) -replace '[\r\n]+', ' '
        [IO.File]::WriteAllText((Join-Path $env:TEMP 'BridgeVM-guest-tools-install.log'), $detail)
    } catch { }
    Write-Host (Get-InstallFailureText $_.Exception)
    Read-Host 'Press Enter to close'
    exit 1
}
