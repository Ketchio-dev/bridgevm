$ErrorActionPreference = 'Stop'
$tokens = $null; $errors = $null
$path = Join-Path $PSScriptRoot 'win-assets/bvagent.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw 'resident agent parse failure' }
$switches = $ast.FindAll({ param($node) $node -is [Management.Automation.Language.SwitchStatementAst] }, $true)
$parts = @()
foreach ($verb in @('WINLIST', 'PING')) {
    $clauses = @($switches | ForEach-Object { $_.Clauses } | Where-Object { $_.Item1.Extent.Text -ceq "'$verb'" })
    if ($clauses.Count -ne 1) { throw "expected exactly one resident $verb clause" }
    $parts += $clauses[0].Item1.Extent.Text + ' ' + $clauses[0].Item2.Extent.Text
}
$dispatch = [scriptblock]::Create('switch ($tok) { ' + ($parts -join "`n") + ' }')
$script:rows = @('WIN 42 7 -10 20 300 180 b25l', 'WIN 43 7 40 60 200 100 dHdv')
function Log([string]$Message) { }
function Get-BvWindowInventoryLines {
    $script:providerCalls++
    switch ($script:mode) {
        'empty' { return }
        'throw' { throw 'private provider detail C:\private\guest' }
        'partial-throw' { Write-Output $script:rows[0]; throw 'private partial provider failure' }
        default { return $script:rows }
    }
}
function Write-Line($Handle, [string]$Line, [string]$What) {
    if ($Handle -ne 123) { throw 'resident handle changed' }
    [void]$script:wire.Add($Line)
}
function Invoke-ResidentToken([string]$tok) {
    $ErrorActionPreference = 'Continue'
    $h = 123
    . $dispatch
}
foreach ($script:mode in @('valid', 'empty', 'throw', 'partial-throw')) {
    $script:providerCalls = 0
    $script:wire = New-Object 'System.Collections.Generic.List[string]'
    Invoke-ResidentToken 'WINLIST'
    $expected = if ($script:mode -eq 'valid') { @($script:rows) + @('WINEND') }
        elseif ($script:mode -eq 'empty') { @('WINEND') } else { @('ERR WINLIST unavailable') }
    if (($script:wire.ToArray() -join '|') -cne ($expected -join '|')) { throw "resident wire mismatch: $script:mode" }
    Invoke-ResidentToken 'PING'
    $expected = @($expected) + @('PONG')
    if ($script:providerCalls -ne 1 -or ($script:wire.ToArray() -join '|') -cne ($expected -join '|')) {
        throw "subsequent PING or provider call count changed: $script:mode"
    }
}

# App windows: WINMIN/WINRESTORE, SHELLBAR and WINWATCH each answer OK or ERR <verb>, a bad
# handle or argument included, through BvWindow (compiled here as C# 5) and Set-BvWinWatch.
$windowSig = $ast.Find({ param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and
    $node.Left.Extent.Text -ceq '$windowSig' }, $true).Right.Expression.Value
if ($PSVersionTable.PSEdition -eq 'Core') { Add-Type -TypeDefinition $windowSig -CompilerOptions '/langversion:5' -ErrorAction Stop }
else { Add-Type -TypeDefinition $windowSig -ErrorAction Stop }
if ($null -eq [BridgeVM.BvWindow].GetMethod('SetBounds') -or $null -eq [BridgeVM.BvWindow].GetMethod('ShowShellBars')) { throw 'BvWindow lost SetBounds or ShowShellBars' }
# WINBOUNDS posts the move to the window's thread (SWP_ASYNCWINDOWPOS), so a hung app cannot stall the command loop.
if ([BridgeVM.BvWindow]::SetBoundsFlags -ne 0x4014 -or -not $windowSig.Contains('SetWindowPos(hWnd, IntPtr.Zero, x, y, w, h, SetBoundsFlags)')) {
    throw "WINBOUNDS SetWindowPos flags are not SWP_NOZORDER|SWP_NOACTIVATE|SWP_ASYNCWINDOWPOS: '$([BridgeVM.BvWindow]::SetBoundsFlags)'"
}
$appClauses = @($switches | ForEach-Object { $_.Clauses } | Where-Object { $_.Item1.Extent.Text -cmatch "'(WINMIN|SHELLBAR|WINWATCH)'" })
if ($appClauses.Count -ne 3) { throw 'expected one WINMIN/WINRESTORE, SHELLBAR and WINWATCH clause each' }
$appDispatch = [scriptblock]::Create('switch ($tok) { ' + (($appClauses | ForEach-Object { $_.Item1.Extent.Text + ' ' + $_.Item2.Extent.Text }) -join "`n") + ' }')
Add-Type -TypeDefinition @'
namespace BridgeVM {
    public static class FakeAppWindows {
        public static string Calls = "";
        public static bool ShowWindowAsync(System.IntPtr hwnd, int cmd) { Calls += hwnd + ":" + cmd + " "; return true; }
        public static int ShowShellBars(bool show) { Calls += "bars:" + show + " "; return 1; }
    }
}
'@
function Set-BvWinWatch([string]$Arg) { return $Arg -cin @('on', 'off') }
function Invoke-AppToken([string]$line) {
    $ErrorActionPreference = 'Continue'
    $h = 123; $W = [BridgeVM.FakeAppWindows]
    $tok, $arg = $line.Split(' ', 2)
    . $appDispatch
}
$script:wire = New-Object 'System.Collections.Generic.List[string]'
foreach ($line in 'WINMIN 42', 'WINRESTORE 42', 'WINMIN nope', 'SHELLBAR hide', 'SHELLBAR show', 'SHELLBAR maybe',
        'WINWATCH on', 'WINWATCH off', 'WINWATCH maybe') { Invoke-AppToken $line }
$expected = 'OK WINMIN|OK WINRESTORE|ERR WINMIN|OK SHELLBAR|OK SHELLBAR|ERR SHELLBAR|OK WINWATCH|OK WINWATCH|ERR WINWATCH'
if (($script:wire.ToArray() -join '|') -cne $expected -or [BridgeVM.FakeAppWindows]::Calls -cne '42:6 42:9 bars:False bars:True ') {
    throw ('app window verbs changed: ' + ($script:wire.ToArray() -join '|') + ' / ' + [BridgeVM.FakeAppWindows]::Calls)
}

# Read-Line writes the window watch's notice between replies (the watch's -4), whole, and only while the window
# watch is on; nothing when an earlier notice already told it all (TakeNotice null).
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Text;
namespace BridgeVM {
    public static class BvClipWatch {
        public static Queue<int> Reads = new Queue<int>();
        public static int Read(IntPtr h, byte[] buf) {
            int r = Reads.Count > 0 ? Reads.Dequeue() : 0;
            if (r <= 0) { return r; }
            byte[] line = Encoding.ASCII.GetBytes("PING\n");
            Array.Copy(line, buf, line.Length);
            return line.Length;
        }
        public static string[] TakeLinks() { return new string[0]; }
        public static string[] TakePrintJobs() { return new string[0]; }
    }
    public static class BvWinWatch {
        public static Queue<string> Notices = new Queue<string>();
        public static string TakeNotice() { string notice = Notices.Count > 0 ? Notices.Dequeue() : ""; return notice.Length > 0 ? notice : null; }
    }
}
'@
$readLine = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Read-Line' }, $true)
. ([scriptblock]::Create($readLine.Extent.Text))
function Is-BadHandle($handle) { return $false }
foreach ($case in @(@($true, 'WINCHANGED|WINCHANGED move=42,-8,20,300,200'), @($false, ''))) {
    $script:BvClipPush = $false; $script:BvPrintWatch = $false; $script:BvLinkWatch = -not $case[0]; $script:BvWinWatch = $case[0]
    $script:BvReadBuffer = New-Object byte[] 16384
    $script:BvPending = New-Object System.Text.StringBuilder
    $script:BvLines = New-Object 'System.Collections.Generic.Queue[string]'
    $script:wire = New-Object 'System.Collections.Generic.List[string]'
    [BridgeVM.BvClipWatch]::Reads.Clear(); foreach ($r in @(-4, -4, -4, 5)) { [BridgeVM.BvClipWatch]::Reads.Enqueue($r) }
    [BridgeVM.BvWinWatch]::Notices.Clear(); foreach ($n in @('WINCHANGED', '', 'WINCHANGED move=42,-8,20,300,200')) { [BridgeVM.BvWinWatch]::Notices.Enqueue($n) }
    $line = Read-Line 123
    if ($line -cne 'PING' -or ($script:wire.ToArray() -join '|') -cne $case[1]) { throw "Read-Line window watch=$($case[0]): '$line', wrote '$($script:wire.ToArray() -join '|')'" }
}
Remove-Item Function:\Get-BvWindowInventoryLines -ErrorAction Stop
$statements = $ast.EndBlock.Statements
$indices = @(for ($i = 0; $i -lt $statements.Count; $i++) {
    if ($statements[$i] -is [Management.Automation.Language.TryStatementAst] -and
        $statements[$i].Extent.Text.Contains('bvagent-window-inventory.ps1')) { $i }
})
if ($indices.Count -ne 1 -or $indices[0] -eq 0) { throw 'expected one optional inventory startup guard' }
$index = $indices[0]
$initialize = [scriptblock]::Create($statements[$index - 1].Extent.Text + "`n" + $statements[$index].Extent.Text)
function Check-Startup([string]$Root, [bool]$Unavailable) {
    $startup = Join-Path $Root 'resident-startup.ps1'; [IO.File]::WriteAllText($startup, $initialize.ToString(), [Text.Encoding]::ASCII)
    $ErrorActionPreference = 'Continue'
    . $startup
    if ($ErrorActionPreference -cne 'Continue') { throw 'startup changed caller error policy' }
    $failed = $false; $result = @()
    try { $result = @(Get-BvWindowInventoryLines) }
    catch { if ($_.Exception.Message -cne 'window-inventory-unavailable') { throw }; $failed = $true }
    if ($failed -ne $Unavailable -or $result.Count -ne 0) { throw 'optional inventory startup did not fail closed' }
}
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('bv-inventory-startup-' + [guid]::NewGuid().ToString('N'))
try {
    foreach ($kind in @('missing', 'invalid', 'empty', 'valid')) {
        $directory = Join-Path $temporary $kind
        [void](New-Item -ItemType Directory -Path $directory -Force -ErrorAction Stop)
        $module = Join-Path $directory 'bvagent-window-inventory.ps1'
        if ($kind -eq 'invalid') { [IO.File]::WriteAllText($module, 'function Broken {', [Text.Encoding]::ASCII) }
        if ($kind -eq 'empty') { [IO.File]::WriteAllText($module, '# no inventory entrypoint', [Text.Encoding]::ASCII) }
        if ($kind -eq 'valid') { [IO.File]::WriteAllText($module, 'function Get-BvWindowInventoryLines { return @() }', [Text.Encoding]::ASCII) }
        Check-Startup $directory ($kind -ne 'valid')
    }
} finally {
    if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction Stop }
}
Write-Output 'PASS: actual resident inventory dispatch, whole-list buffering, ERR-only failure, PING continuity, app window verbs, WINCHANGED between replies and optional startup guards (no native calls)'
