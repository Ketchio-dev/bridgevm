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
        public static bool FocusListed(long hwnd, uint pid) { Calls += "focus:" + hwnd + ":" + pid + " "; return pid == 7; }
        // 7: a window of a more privileged process (UAC's request in the taskbar) refuses ShowWindowAsync.
        public static bool ShowWindowAsync(System.IntPtr hwnd, int cmd) { Calls += hwnd + ":" + cmd + " "; return hwnd.ToInt64() != 7; }
        public static bool PostMessage(System.IntPtr hwnd, uint msg, System.IntPtr w, System.IntPtr l) { Calls += "post:" + hwnd + ":" + msg + ":" + w + " "; return true; }
        public static int ShowShellBars(bool show) { Calls += "bars:" + show + " "; return 1; }
        public static string BarStateFile;
        public static void TakeBarSpace() { Calls += "take "; }
        public static void GiveBackBarSpace() { Calls += "give "; }
        public static void RetryGiveBack() { Calls += "retry "; }
        public static bool BarsHidden;
        public static int Shown;
        public static System.Func<bool> ShellBarShown = delegate { Calls += "shown? "; return Shown-- > 0; };
    }
}
'@
function Set-BvWinWatch([string]$Arg) { return $Arg -cin @('on', 'off') }
function Invoke-AppToken([string]$line) {
    $ErrorActionPreference = 'Continue'
    $h = 123; $W = [BridgeVM.FakeAppWindows]
    $tok, $arg = $line.Split(' ', 2)
    . $appDispatch
    # The resident loop reuses this variable as a path in DROPDIR and DROPBEG.
    if ($arg.StartsWith('focus:')) { $ErrorActionPreference = 'Stop'; $target = 'Example\Folder' }
}
$script:wire = New-Object 'System.Collections.Generic.List[string]'
foreach ($line in 'WINMIN 42', 'WINRESTORE 42', 'WINRESTORE 7', 'WINMIN 7', 'WINMIN nope', 'SHELLBAR hide', 'SHELLBAR show', 'SHELLBAR maybe',
        'WINWATCH on', 'WINWATCH off', 'WINWATCH maybe') { Invoke-AppToken $line }
$expected = 'OK WINMIN|OK WINRESTORE|OK WINRESTORE|OK WINMIN|ERR WINMIN|OK SHELLBAR|OK SHELLBAR|ERR SHELLBAR|OK WINWATCH|OK WINWATCH|ERR WINWATCH'
if (($script:wire.ToArray() -join '|') -cne $expected -or [BridgeVM.FakeAppWindows]::Calls -cne '42:6 42:9 7:9 post:7:274:61728 7:6 post:7:274:61472 take bars:False give bars:True ') {
    throw ('app window verbs changed: ' + ($script:wire.ToArray() -join '|') + ' / ' + [BridgeVM.FakeAppWindows]::Calls)
}

. (Join-Path $PSScriptRoot 'win-assets/bvagent-window-inventory.ps1')
function Get-BvWindowInventoryType { return [BridgeVM.FakeAppWindows] }
# Older Tools reject these nonnumeric arguments. They must never become raw restore requests.
[BridgeVM.FakeAppWindows]::Calls = ''
$script:wire.Clear()
$tag = '12345678-1234-1234-1234-123456789abc'
foreach ($request in "42:7:$tag", "42:8:$tag", "42:7:", "42:7:$tag extra", "9223372036854775808:7:$tag", "42:4294967296:$tag") {
    Invoke-AppToken ("WINRESTORE focus:" + $request)
}
if (($script:wire.ToArray() -join '|') -cne 'OK WINRESTORE|ERR WINRESTORE|ERR WINRESTORE|ERR WINRESTORE|ERR WINRESTORE|ERR WINRESTORE' -or
    [BridgeVM.FakeAppWindows]::Calls -cne 'focus:42:7 focus:42:8 ') { throw 'checked window focus or refusal changed' }

# The agent's start gives the taskbar's space back before it shows the bars, with the record kept per
# user, and the idle poll retries a give-back no taskbar answered yet.
$startup = @($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Extent.Text.Contains('ShowShellBars($true)') })
$idle = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -ceq '$null -eq $line' }, $true))
if ($startup.Count -ne 1 -or $idle.Count -ne 1) { throw 'expected one start-up ShowShellBars and one idle branch' }
$savedLocalAppData = $env:LOCALAPPDATA
$localRoot = Join-Path ([IO.Path]::GetTempPath()) ('bv-taskbar-start-' + [guid]::NewGuid().ToString('N'))
$record = [IO.Path]::Combine($localRoot, 'BridgeVM', 'taskbar-autohide.restore')
[void](New-Item -ItemType Directory -Path (Split-Path -Parent $record) -Force -ErrorAction Stop)
[IO.File]::WriteAllText($record, '0')
$script:startLog = @()
try {
    $env:LOCALAPPDATA = $localRoot
    [BridgeVM.FakeAppWindows]::Calls = ''
    & { $W = [BridgeVM.FakeAppWindows]; function Log([string]$Message) { $script:startLog += $Message }; . ([scriptblock]::Create($startup[0].Extent.Text)) }
    & { $W = [BridgeVM.FakeAppWindows]; $line = $null; function Log-PortInfo { }; . ([scriptblock]::Create($idle[0].Extent.Text)) }
} finally {
    $env:LOCALAPPDATA = $savedLocalAppData
    Remove-Item -LiteralPath $localRoot -Recurse -Force -ErrorAction Stop
}
if ([BridgeVM.FakeAppWindows]::Calls -cne 'give bars:True retry ' -or [BridgeVM.FakeAppWindows]::BarStateFile -cne $record -or
    ($script:startLog -join '|') -cne 'TASKBAR auto-hide given back at start: False') {
    throw ('start-up or idle taskbar restore changed: ' + [BridgeVM.FakeAppWindows]::Calls + ' / ' + [BridgeVM.FakeAppWindows]::BarStateFile + ' / ' + ($script:startLog -join '|'))
}

# The real Take/GiveBackBarSpace over fake ABM_GETSTATE/ABM_SETSTATE: auto-hide set and recorded only
# when it was off (other state bits kept), set back and the record deleted by show or a start, kept and
# retried while no taskbar answers until a hide comes first, and a user's own auto-hide never touched.
$bar = [BridgeVM.BvWindow]
$script:barState = 0; $script:barSets = ''; $script:barAnswers = $true
$bar::GetBarState = [Func[int]]{ $script:barState }
$bar::SetBarState = [Func[int, bool]]{ param($s) $script:barSets += [string]$s + ' '; if ($script:barAnswers) { $script:barState = $s }; $script:barAnswers }
$barRoot = Join-Path ([IO.Path]::GetTempPath()) ('bv-taskbar-' + [guid]::NewGuid().ToString('N'))
$bar::BarStateFile = [IO.Path]::Combine($barRoot, 'BridgeVM', 'taskbar-autohide.restore')
function Check-Bar([string]$Case, [scriptblock]$Steps, [int]$State, [string]$Sets, $Record) {
    $script:barSets = ''
    & $Steps
    $file = if ([IO.File]::Exists($bar::BarStateFile)) { [IO.File]::ReadAllText($bar::BarStateFile) } else { $null }
    if ($script:barState -ne $State -or $script:barSets -cne $Sets -or $file -cne $Record) {
        throw "taskbar auto-hide ${Case}: state $($script:barState), set '$($script:barSets)', record '$file'"
    }
}
try {
    $script:barState = 2
    Check-Bar 'hide when off' { $bar::TakeBarSpace(); $bar::TakeBarSpace() } 3 '3 ' '2'
    Check-Bar 'show after hide' { $bar::GiveBackBarSpace(); $bar::GiveBackBarSpace() } 2 '2 ' $null
    $script:barState = 1
    Check-Bar 'user auto-hide' { $bar::TakeBarSpace(); $bar::GiveBackBarSpace() } 1 '' $null
    $script:barState = -1
    Check-Bar 'no taskbar at hide' { $bar::TakeBarSpace(); $bar::GiveBackBarSpace() } -1 '' $null
    $script:barState = 0
    Check-Bar 'hide before a stop' { $bar::TakeBarSpace() } 1 '1 ' '0'
    $script:barAnswers = $false
    Check-Bar 'start before the taskbar' { $bar::GiveBackBarSpace(); $bar::RetryGiveBack() } 1 '0 0 ' '0'
    $script:barAnswers = $true
    Check-Bar 'taskbar answers' { $bar::RetryGiveBack(); $bar::RetryGiveBack() } 0 '0 ' $null
    Check-Bar 'hide again' { $bar::TakeBarSpace() } 1 '1 ' '0'
    $script:barAnswers = $false
    Check-Bar 'hide ends the retry' { $bar::GiveBackBarSpace(); $bar::TakeBarSpace(); $bar::RetryGiveBack() } 1 '0 ' '0'
    $script:barAnswers = $true
    Check-Bar 'show after all' { $bar::GiveBackBarSpace() } 0 '0 ' $null
    # A record another process has open at a start (a transient lock) is given back by the idle retry once it can be read.
    Check-Bar 'hide before a crash' { $bar::TakeBarSpace() } 1 '1 ' '0'
    Check-Bar 'record locked at a start' {
        $lock = [IO.File]::Open($bar::BarStateFile, 'Open', 'ReadWrite', 'None')
        try { $bar::GiveBackBarSpace(); $bar::RetryGiveBack() } finally { $lock.Dispose() }
        $bar::RetryGiveBack(); $bar::RetryGiveBack()
    } 0 '0 ' $null
} finally {
    if (Test-Path -LiteralPath $barRoot) { Remove-Item -LiteralPath $barRoot -Recurse -Force -ErrorAction Stop }
}

# Read-Line writes the window watch's notice between replies (the watch's -4), whole, and only while the window
# watch is on; nothing when an earlier notice already told it all (TakeNotice null). A taskbar shown again while
# hidden for App Windows (Explorer restarted; seen live inside the app windows) is hidden again at the next notice
# of a change other than moves (a drag's move notices check nothing).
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
$W = [BridgeVM.FakeAppWindows]
foreach ($case in @(@($true, 'WINCHANGED|WINCHANGED move=42,-8,20,300,200', 'shown? take bars:False '), @($false, '', ''))) {
    $W::BarsHidden = $true; $W::Shown = 1; $W::Calls = ''
    $script:BvClipPush = $false; $script:BvPrintWatch = $false; $script:BvLinkWatch = -not $case[0]; $script:BvWinWatch = $case[0]
    $script:BvReadBuffer = New-Object byte[] 16384
    $script:BvPending = New-Object System.Text.StringBuilder
    $script:BvLines = New-Object 'System.Collections.Generic.Queue[string]'
    $script:wire = New-Object 'System.Collections.Generic.List[string]'
    [BridgeVM.BvClipWatch]::Reads.Clear(); foreach ($r in @(-4, -4, -4, 5)) { [BridgeVM.BvClipWatch]::Reads.Enqueue($r) }
    [BridgeVM.BvWinWatch]::Notices.Clear(); foreach ($n in @('WINCHANGED', '', 'WINCHANGED move=42,-8,20,300,200')) { [BridgeVM.BvWinWatch]::Notices.Enqueue($n) }
    $line = Read-Line 123
    if ($line -cne 'PING' -or ($script:wire.ToArray() -join '|') -cne $case[1] -or $W::Calls -cne $case[2]) {
        throw "Read-Line window watch=$($case[0]): '$line', wrote '$($script:wire.ToArray() -join '|')', taskbar '$($W::Calls)'"
    }
}
$W::BarsHidden = $false; $W = $null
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
Write-Output 'PASS: actual resident inventory dispatch, whole-list buffering, ERR-only failure, PING continuity, app window verbs, taskbar auto-hide taken and given back, WINCHANGED between replies and optional startup guards (no native calls)'
