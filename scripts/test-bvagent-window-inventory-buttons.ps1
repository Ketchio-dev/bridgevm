# Exercise the resident's actual dispatch, framing and refusal paths without a live desktop.
$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot 'win-assets'
. (Join-Path $root 'bvagent-window-inventory.ps1')
# The installed resident runs on Windows PowerShell, not the Core runtime.
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    $types = [type[]]@([string], [IO.Pipes.PipeDirection], [int], [IO.Pipes.PipeTransmissionMode],
        [IO.Pipes.PipeOptions], [int], [int], [IO.Pipes.PipeSecurity])
    if (![IO.Pipes.NamedPipeServerStream].GetConstructor($types) -or
        ![IO.Pipes.NamedPipeServerStream].GetMethod('WaitForConnectionAsync', [type[]]@())) { throw 'pipe API' }
}
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'bvagent.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'agent parse' }
$verbs = $ast.FindAll({param($n) $n -is [Management.Automation.Language.SwitchStatementAst]}, $true)
$clauses = @($verbs | ForEach-Object { $_.Clauses } | Where-Object { $_.Item1.Extent.Text -cin "'BUTTONS1'", "'PING'" })
if ($clauses.Count -ne 2) { throw 'resident verb missing' }
$invoke = [scriptblock]::Create('switch ($tok) { ' + (($clauses | ForEach-Object { $_.Item1.Extent.Text + ' ' + $_.Item2.Extent.Text }) -join [char]10) + ' }')
$writer = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Write-CommandResult'}, $true)
. ([scriptblock]::Create($writer.Extent.Text))
function Write-Line($Handle, $Line, $What) { $Line }
function Get-BvButtonFrame($Handle, $Owner) {
    if ($Handle -ne '42' -or $Owner -ne 7) { throw 'wrong target' }
    $script:reads++
    if ($script:fail -eq 'move' -and $script:reads -eq 2) { return '21 10 400 300' }
    return '20 10 400 300'
}
function Request-BvButtonRows([string]$Request) {
    $script:calls++
    if ($script:fail -eq 'timeout') { throw 'private observer detail' }
    if ($script:fail -eq 'mismatch') { $Request = 'other' }
    return "BVCONTROLS1 $Request 20 10 400 300 0"
}
function Dispatch([string]$tok, [string]$arg) {
    $ErrorActionPreference = 'Continue'
    $h = 123
    . $invoke
}
$tag = '12345678-1234-1234-1234-123456789abc'
$request = "$tag 42 7"
$failure = 'OUT 1 ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes('BVCONTROLS1 unavailable'))
$script:calls = 0
$script:BvButtonsAvailable = $false
if ((Dispatch BUTTONS1 $request) -cne $failure) { throw 'missing observer' }
$script:BvButtonsAvailable = $true
foreach ($bad in @('', "$tag 0 7", "$tag 42 8", "$tag 042 7", "$tag 42 7 extra", $request.ToUpperInvariant(), ($request + [char]10))) {
    if ((Dispatch BUTTONS1 $bad) -cne $failure) { throw 'invalid request' }
}
if ($script:calls) { throw 'invalid request reached the observer' }
foreach ($script:fail in 'timeout','move','mismatch','success') {
    $script:reads = 0
    $before = $script:calls
    $lines = @(Dispatch BUTTONS1 $request; Dispatch PING '')
    $expected = if ($script:fail -eq 'success') { 'OUT 0 ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("BVCONTROLS1 $request 20 10 400 300 0")) } else { $failure }
    if ($lines.Count -ne 2 -or $lines[0] -cne $expected -or $lines[1] -cne 'PONG' -or $script:calls -ne $before + 1) { throw "terminal mismatch: $script:fail" }
}
function Read-Fixture([byte[]]$Frame, [int]$Elapsed = 0) {
    $pipe = [IO.MemoryStream]::new($Frame)
    try { Read-BvButtonReply $pipe ([pscustomobject]@{ElapsedMilliseconds=$Elapsed}) } finally { $pipe.Dispose() }
}
[byte[]]$frame = [BitConverter]::GetBytes([int]24576) + [byte[]]([byte]65) * 24576
if ((Read-Fixture $frame).Length -ne 24576) { throw 'maximum reply' }
foreach ($bad in @(@(0,0,0,0), @(1,96,0,0), @(1,0,0), @(2,0,0,0,65), @(1,0,0,0,255), @(1,0,0,0,13))) {
    try { $null = Read-Fixture $bad } catch { continue }
    throw 'invalid framing'
}
try { $null = Read-Fixture $frame 8500; throw 'late reply accepted' } catch { if ($_.Exception.Message -ne 'timeout') { throw } }
# The last read can complete after the deadline even when Wait reports success.
$clock = [pscustomobject]@{Ticks=0}
$clock | Add-Member ScriptProperty ElapsedMilliseconds { $this.Ticks++; if ($this.Ticks -ge 4) { 8501 } else { 8499 } }
$pipe = [IO.MemoryStream]::new($frame)
try {
    try { $null = Read-BvButtonReply $pipe $clock; throw 'late final bytes accepted' }
    catch { if ($_.Exception.Message -ne 'timeout') { throw } }
} finally { $pipe.Dispose() }
'PASS: one bounded observer reply, changed target, invalid request, missing helper and PING continuity'
