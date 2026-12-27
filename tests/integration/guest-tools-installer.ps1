$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$path = Join-Path $root 'scripts/win-assets/bvagent-install.ps1'
$t = $null; $e = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$t, [ref]$e)
if ($e.Count) { throw ($e | Out-String) }
# Exercise ACL validation without requiring a Windows host.
$definition = $ast.Find({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Assert-ToolsFolder'}, $true)
Invoke-Expression $definition.Extent.Text
$failureDefinition = $ast.Find({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Get-InstallFailureText'}, $true)
Invoke-Expression $failureDefinition.Extent.Text
$driversDefinition = $ast.Find({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Get-ToolsDrivers'}, $true)
Invoke-Expression $driversDefinition.Extent.Text
$drive = Join-Path ([IO.Path]::GetTempPath()) ('bv-tools-drivers-' + [guid]::NewGuid().ToString('N'))
try {
    [void][IO.Directory]::CreateDirectory($drive)
    if (@(Get-ToolsDrivers $drive).Count -ne 0) { throw 'ASSERT: a drive without drivers must install the agent alone' }
    [void][IO.Directory]::CreateDirectory((Join-Path $drive 'drivers/vioserial'))
    [IO.File]::WriteAllText((Join-Path $drive 'drivers/vioserial/vioser.inf'), 'x')
    if (@(Get-ToolsDrivers $drive).Name -ne 'vioser.inf') { throw 'ASSERT: drivers on the drive must be found' }
} finally { Remove-Item -LiteralPath $drive -Recurse -Force }
$declined = New-Object ComponentModel.Win32Exception 1223
$wrapped = New-Object InvalidOperationException 'This command cannot be run due to the error: The operation was canceled by the user.', $declined
foreach ($exception in @($declined, $wrapped)) {
    if ((Get-InstallFailureText $exception) -notlike 'Guest Tools needs administrator approval.*') { throw 'ASSERT: a declined administrator prompt must say to approve it' }
}
if ((Get-InstallFailureText (New-Object IO.IOException 'disk full')) -notlike 'Guest Tools could not be installed.*') { throw 'ASSERT: other failures keep the general sentence' }
$folderDefinition = $ast.Find({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'New-ToolsFolder'}, $true)
$expectedSddl = 'O:S-1-5-32-544D:PAI(A;OICI;FA;;;S-1-5-18)(A;OICI;FA;;;S-1-5-32-544)(A;OICI;0x1200a9;;;S-1-5-32-545)'
if (-not $folderDefinition.Extent.Text.Contains($expectedSddl)) { throw 'ASSERT: tools folder must grant Users read-execute without write, matching first boot' }
if ($PSVersionTable.PSEdition -eq 'Desktop' -or $IsWindows) {
    $descriptor = New-Object Security.AccessControl.DirectorySecurity
    $descriptor.SetSecurityDescriptorSddlForm($expectedSddl)
    $users = @($descriptor.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) | Where-Object {$_.IdentityReference.Value -eq 'S-1-5-32-545'})
    if ($users.Count -ne 1 -or [int]$users[0].FileSystemRights -ne 0x1200a9) { throw 'ASSERT: parsed Users ACE must be read-execute only' }
} else { Write-Output 'INFO: macOS checks exact SDDL string; Windows parses the descriptor' }
$script:owner='S-1-5-32-544'; $script:rules=@(); $script:attributes=0
function Get-Item { param($LiteralPath,[switch]$Force) [pscustomobject]@{Attributes=$script:attributes} }
function Get-Acl {
    param($LiteralPath)
    $acl=[pscustomobject]@{}
    $acl | Add-Member ScriptMethod GetOwner { param($sid) [pscustomobject]@{Value=$script:owner} }
    $acl | Add-Member ScriptMethod GetAccessRules { param($a,$b,$sid) $script:rules }
    return $acl
}
Assert-ToolsFolder 'safe'
$script:rules=@([pscustomobject]@{PropagationFlags=0;AccessControlType='Allow';IdentityReference=[pscustomobject]@{Value='S-1-5-32-545'};FileSystemRights=0x1200a9})
Assert-ToolsFolder 'safe'
# Recorded after the app's agent update created BridgeVM with inherited Program Files ACLs.
$script:rules=@([pscustomobject]@{PropagationFlags=0;AccessControlType='Allow';IdentityReference=[pscustomobject]@{Value='S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'};FileSystemRights=2032127})
$accepted=$true; try { Assert-ToolsFolder 'safe' } catch { $accepted=$false }
if (-not $accepted) { throw 'ASSERT: recorded TrustedInstaller FullControl on an administrator-owned folder is safe' }
$script:rules=@([pscustomobject]@{PropagationFlags=0;AccessControlType='Allow';IdentityReference=[pscustomobject]@{Value='S-1-5-32-545'};FileSystemRights=0x116})
$rejected=$false; try { Assert-ToolsFolder 'unsafe' } catch { $rejected=$true }
if (-not $rejected) { throw 'user-writable folder was accepted' }
$script:rules=@([pscustomobject]@{PropagationFlags=0;AccessControlType='Allow';IdentityReference=[pscustomobject]@{Value='S-1-15-2-1'};FileSystemRights=0x116})
$rejected=$false; try { Assert-ToolsFolder 'unsafe' } catch { $rejected=$true }
if (-not $rejected) { throw 'application-package write access was accepted' }
$script:rules=@(); $script:owner='S-1-5-21-1234'
$rejected=$false; try { Assert-ToolsFolder 'unsafe' } catch { $rejected=$true }
if (-not $rejected) { throw 'user-owned folder was accepted' }
# File publication is exercised with real temp files; only Windows ACL, task and process operations are replaced.
$names = @('Invoke-ToolsRetry', 'Remove-ToolsFolder', 'Stop-ToolsAgent', 'Assert-ToolsFiles', 'Install-ToolsFiles')
foreach ($definition in $ast.FindAll({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -in $names}, $true)) {
    . ([scriptblock]::Create($definition.Extent.Text))
}
$script:unsafe=''
function Assert-ToolsFolder { param($Path) if ($script:unsafe -and $Path -eq $script:unsafe) { throw 'Unsafe folder owner' } }
function New-ToolsFolder { param($Path) [void][IO.Directory]::CreateDirectory($Path) }
function Copy-ToolsFile { param($Source,$Destination) [IO.File]::WriteAllBytes($Destination,[IO.File]::ReadAllBytes($Source)) }
function Start-Sleep { param($Milliseconds) }
$script:starts=0
function Start-ScheduledTask { [CmdletBinding()] param($TaskName) $script:starts++ }

# Only the agent run from this folder stops: not this process, another folder's agent or a script that names the path.
$script:stopped=@(); $script:stoppedTasks=@()
function Stop-ScheduledTask { [CmdletBinding()] param($TaskName) $script:stoppedTasks += $TaskName }
function Stop-Process { [CmdletBinding()] param($Id,[switch]$Force) $script:stopped += $Id }
function Wait-Process { [CmdletBinding()] param($Id,$Timeout) }
$folder=Join-Path ([IO.Path]::GetTempPath()) 'Program Files/BridgeVM/GuestTools'
$agent=Join-Path $folder 'bvagent.ps1'
function Get-CimInstance {
    param($ClassName,$Filter)
    $lines=@{
        1000001="powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$agent`""
        1000002="powershell.exe -NoProfile -File `"$(Join-Path $folder 'bvagent-install.ps1')`""
        1000003='powershell.exe -NoProfile -File "C:\Program Files\BridgeVM\Agent\0123456789abcdef\bvagent.ps1"'
        1000004="powershell.exe -NoProfile -File `"C:\mine.ps1`" -File `"$agent`""
        1000005="powershell.exe -Command `"Get-Content '$agent'`""
        1000006=$null
    }
    $lines[$PID]=$lines[1000001]
    foreach ($id in $lines.Keys) { [pscustomobject]@{ProcessId=$id;CommandLine=$lines[$id]} }
}
if (Get-Command Stop-ToolsAgent -ErrorAction SilentlyContinue) {
    Stop-ToolsAgent $folder
    if (($script:stopped -join ',') -ne '1000001' -or ($script:stoppedTasks -join ',') -ne 'BridgeVM Guest Agent') { throw "ASSERT: only this folder's agent and its task must stop, stopped: $($script:stopped -join ',')" }
}

$script:stops=0; $script:onStop={}
function Stop-ToolsAgent { param($Folder) $script:stops++; & $script:onStop }
$work=Join-Path ([IO.Path]::GetTempPath()) ('bv-tools-contract-'+[guid]::NewGuid().ToString('N'))
$source=Join-Path $root 'scripts/win-assets';$stage=Join-Path $work 'GuestTools.new';$target=Join-Path $work 'GuestTools';$old=Join-Path $work 'GuestTools.old'
function Assert-Installed([string]$Case) {
    if ((Test-Path $stage) -or (Test-Path $old)) { throw "ASSERT: $Case must leave no GuestTools.new or GuestTools.old" }
    $installed=@(Get-ChildItem $target -Force)
    if ($installed.Count -ne 11) { throw "ASSERT: $Case must install exactly 11 files" }
    foreach ($file in $installed) {
        if ((Get-FileHash $file.FullName).Hash -ne (Get-FileHash (Join-Path $source $file.Name)).Hash) { throw "ASSERT: $Case must install the current $($file.Name)" }
    }
}
function Set-DamagedTools {
    Remove-Item -LiteralPath (Join-Path $target 'bvagent.ps1') -Force
    [IO.File]::WriteAllText((Join-Path $target 'bvagent-task.ps1'),'older')
    [IO.File]::WriteAllText((Join-Path $target 'extra.txt'),'extra')
    $script:stops=0; $script:starts=0
}
function Assert-DamagedKept([string]$Case) {
    if ((Test-Path (Join-Path $target 'bvagent.ps1')) -or -not (Test-Path (Join-Path $target 'extra.txt')) -or [IO.File]::ReadAllText((Join-Path $target 'bvagent-task.ps1')) -ne 'older') { throw "ASSERT: $Case must keep the old folder as it was" }
}
function Get-InstallError([string]$Unsafe) {
    $script:unsafe=$Unsafe
    try { Install-ToolsFiles $source $stage $target; return '' } catch { return $_.Exception.Message } finally { $script:unsafe='' }
}
try {
    [void][IO.Directory]::CreateDirectory($stage)
    [IO.File]::WriteAllText((Join-Path $stage 'junk'),'leftover')
    Install-ToolsFiles $source $stage $target
    Assert-Installed 'a first install over leftover staging'

    Set-DamagedTools
    (New-Object IO.FileInfo (Join-Path $target 'extra.txt')).IsReadOnly=$true
    $message=Get-InstallError ''
    if ($message) { throw "ASSERT: damaged tools must be repaired, not refused: $message" }
    Assert-Installed 'repairing damaged tools'
    if ($script:stops -lt 1) { throw 'ASSERT: the agent must stop before its folder is replaced' }

    $stamp=New-Object DateTime 2020,1,2,3,4,6,([DateTimeKind]::Utc)
    [IO.File]::SetLastWriteTimeUtc((Join-Path $target 'bvagent.ps1'),$stamp)
    [void][IO.Directory]::CreateDirectory($old)
    $script:stops=0
    Install-ToolsFiles $source $stage $target
    Assert-Installed 'an identical retry'
    if ($script:stops -ne 0 -or [IO.File]::GetLastWriteTimeUtc((Join-Path $target 'bvagent.ps1')) -ne $stamp) { throw 'ASSERT: an identical copy must be kept and its agent left running' }

    # The first move fails: an open file blocks it on Windows, an occupied name everywhere.
    Set-DamagedTools
    $script:held=$null
    $script:onStop={
        if ($script:stops -eq 1) { $script:held=[IO.File]::Open((Join-Path $target 'bvagent-task.ps1'),'Open','Read','Read'); [void][IO.Directory]::CreateDirectory($old) }
        elseif ($script:held) { $script:held.Dispose(); $script:held=$null; [IO.Directory]::Delete($old) }
    }
    try { $message=Get-InstallError '' } finally { if ($script:held) { $script:held.Dispose() }; $script:onStop={} }
    if ($message) { throw "ASSERT: a briefly locked folder must be retried: $message" }
    Assert-Installed 'a briefly locked folder'

    # The staged copy disappears after its check, so publishing fails for real.
    Set-DamagedTools
    $script:onStop={ if (Test-Path $stage) { [IO.Directory]::Delete($stage,$true) } }
    $message=Get-InstallError ''
    $script:onStop={}
    if (-not $message -or (Test-Path $old) -or $script:starts -ne 1) { throw 'ASSERT: a failed publish must fail, put the old folder back and start its agent' }
    Assert-DamagedKept 'a failed publish'

    # Refused before the agent stops: the target, the moved-aside copy, a file of the staged copy.
    $script:stops=0
    if ((Get-InstallError $target) -ne 'Unsafe folder owner' -or (Test-Path $stage)) { throw 'ASSERT: an unsafe target must be refused before staging' }
    Assert-DamagedKept 'an unsafe target'
    [void][IO.Directory]::CreateDirectory($old)
    if ((Get-InstallError $old) -ne 'Unsafe folder owner' -or -not (Test-Path $old)) { throw 'ASSERT: an unsafe moved-aside folder must be refused and stay' }
    Assert-DamagedKept 'an unsafe moved-aside folder'
    [IO.Directory]::Delete($old)
    if ((Get-InstallError (Join-Path $stage 'bvagent.ps1')) -ne 'Unsafe folder owner') { throw 'ASSERT: an unsafe staged file must be refused' }
    Assert-DamagedKept 'an unsafe staged file'
    if ($script:stops -ne 0) { throw 'ASSERT: a refused install must leave the agent running' }

    # A run that ended between its two moves left only the moved-aside folder and the staged copy.
    [IO.Directory]::Move($target,$old)
    if ((Get-InstallError $old) -ne 'Unsafe folder owner' -or (Test-Path $target) -or -not (Test-Path $old)) { throw 'ASSERT: an unsafe moved-aside folder must not be put back' }
    if ((Get-InstallError (Join-Path $stage 'bvagent.ps1')) -ne 'Unsafe folder owner' -or -not (Test-Path $target)) { throw 'ASSERT: the moved-aside folder must be back before a new copy is tried' }
    Assert-DamagedKept 'a failure after an interrupted swap'
    [IO.Directory]::Move($target,$old)
    Install-ToolsFiles $source $stage $target
    Assert-Installed 'an interrupted swap'
} finally { if(Test-Path $work){Remove-Item $work -Recurse -Force} }
'PASS: SDDL/read-execute and 6 ACL cases; agent stop selection; first install, repair, identical retry, locked retry, rollback, refusals and interrupted swap'
