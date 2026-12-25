$ErrorActionPreference = 'Stop'
# Another contract test in this session may have compiled the agent's types already: run in a fresh process.
if ('BridgeVM.BvWinWatch' -as [type]) {
    & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    if ($LASTEXITCODE -ne 0) { throw "window watch contract failed in a fresh process ($LASTEXITCODE)" }
    return
}
# The window watch's notice (BvWinWatch.TakeNotice, bvagent.ps1) as the agent compiles it, C# 5 on PowerShell 7,
# with a model of the windows' frames in the same assembly: no window hooks and no native calls, so it runs on
# the Mac too. Moves only: WINCHANGED move=<hwnd>,<x>,<y>,<w>,<h> per window (outer=<hwnd>,... after it when its
# window rect differs); anything else: a plain WINCHANGED.
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'win-assets/bvagent.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw 'agent parse failure' }
$source = $ast.Find({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and
    $n.Left.Extent.Text -ceq '$script:BvClipWatchSource' }, $true).Right.Expression.Value
$model = @'
namespace BridgeVM {
    public static class FrameModel {
        public static System.Collections.Generic.Dictionary<long, int[]> Frames = new System.Collections.Generic.Dictionary<long, int[]>();
        public static System.Collections.Generic.Dictionary<long, string> Classes = new System.Collections.Generic.Dictionary<long, string>();
        public static System.Collections.Generic.Dictionary<long, string> Titles = new System.Collections.Generic.Dictionary<long, string>();
        public static void Install() { BvWinWatch.ReadFrame = Read; BvWinWatch.ClassOf = ClassOf; BvWinWatch.TitleOf = TitleOf; }
        static int[] Read(System.IntPtr hwnd) { int[] frame; return Frames.TryGetValue(hwnd.ToInt64(), out frame) ? frame : null; }
        static string ClassOf(System.IntPtr hwnd) { string name; return Classes.TryGetValue(hwnd.ToInt64(), out name) ? name : null; }
        static string TitleOf(System.IntPtr hwnd) { string title; return Titles.TryGetValue(hwnd.ToInt64(), out title) ? title : null; }
    }
}
'@
if ($PSVersionTable.PSEdition -eq 'Core') { Add-Type -TypeDefinition ($source + "`n" + $model) -CompilerOptions '/langversion:5' -ErrorAction Stop }
else { Add-Type -TypeDefinition ($source + "`n" + $model) -ErrorAction Stop }
[BridgeVM.FrameModel]::Install()
$frames = [BridgeVM.FrameModel]::Frames
$frames[42] = [int[]](-8, 20, 300, 200); $frames[43] = [int[]](0, 0, 10, 10)
$move = 0x800B; $show = 0x8002; $hide = 0x8003; $foreground = 0x0003; $rename = 0x800C
function Note([uint32]$ev, [long]$hwnd) { [BridgeVM.BvWinWatch]::Note($ev, [IntPtr]$hwnd) }
function Expect([string]$want, [string]$what) {
    $got = [BridgeVM.BvWinWatch]::TakeNotice()
    if (($want -eq '' -and $null -ne $got) -or ($want -ne '' -and $got -cne $want)) { throw "$what`: got '$got', want '$want'" }
}

Note $move 42; Note $move 43; Note $move 42
Expect 'WINCHANGED move=42,-8,20,300,200 move=43,0,0,10,10' 'moves only, one token per window'
Expect '' 'an earlier notice told it all'
Note $move 42; Note $show 43
Expect 'WINCHANGED' 'a window shown: list again'
Note $move 44
Expect 'WINCHANGED' 'a frame that cannot be read (gone, minimized, cloaked): list again'
# With the window rect read too: outer= after the move when Windows' invisible resize border is around the frame.
$frames[45] = [int[]](-8, 20, 300, 200, -15, 20, 314, 207); $frames[46] = [int[]](0, 0, 10, 10, 0, 0, 10, 10)
Note $move 45; Note $move 46
Expect 'WINCHANGED move=45,-8,20,300,200 outer=45,-15,20,314,207 move=46,0,0,10,10' 'outer= only for a window rect around the frame'
foreach ($hwnd in 100..107) { $frames[$hwnd] = [int[]]($hwnd, 1, 2, 3) }
foreach ($hwnd in 100..107) { Note $move $hwnd }
Expect ((@('WINCHANGED') + @(100..107 | ForEach-Object { "move=$_,$_,1,2,3" })) -join ' ') "$([BridgeVM.BvWinWatch]::MaxMoves) windows"
foreach ($hwnd in 100..107) { Note $move $hwnd }
Note $move 42
Expect 'WINCHANGED' 'more windows than MaxMoves: list again'
# Windows a list never has (the desktop, a second display's taskbar, tooltips) change nothing, but a foreground change
# counts. The taskbar is listed while Windows shows it (App Windows' Show Windows Taskbar): its moves (auto-hide
# sliding it) move its row, and a new one Explorer shows (Explorer restarted) is listed.
$classes = [BridgeVM.FrameModel]::Classes
$classes[60] = 'tooltips_class32'; $classes[61] = 'Shell_TrayWnd'; $classes[62] = 'Notepad'
$classes[70] = 'Shell_SecondaryTrayWnd'
$frames[61] = [int[]](0, 977, 1920, 48)
Note $show 60; Note $hide 60
Expect '' 'a tooltip shown and hidden'
Note $move 70
Expect '' "a second display's taskbar sliding"
Note $move 61
Expect 'WINCHANGED move=61,0,977,1920,48' 'the shown taskbar sliding (auto-hide)'
Note $show 61
Expect 'WINCHANGED' 'a new taskbar shown (Explorer restarted)'
Note $foreground 61
Expect 'WINCHANGED' 'a foreground change to the taskbar'
Note $show 62
Expect 'WINCHANGED' 'an app window shown'
# Notepad sets its unchanged title again at every keystroke: no new list for that, but for a new title.
$titles = [BridgeVM.FrameModel]::Titles
$titles[62] = '*notes - Notepad'
Note $rename 62
Expect 'WINCHANGED' 'a window renamed'
Note $rename 62; Note $rename 62
Expect '' 'the same title set again while typing'
$titles[62] = 'notes - Notepad'
Note $rename 62
Expect 'WINCHANGED' 'a window renamed again (saved)'
Note $rename 63
Expect 'WINCHANGED' 'a rename whose title cannot be read'
# UAC's secure desktop, the lock screen and Ctrl+Alt+Delete open another desktop with no window event on this one:
# SYSTEM_DESKTOPSWITCH (no window) is hooked and counts, so the list's secure-desktop row comes and goes at once.
$flags = [Reflection.BindingFlags]'NonPublic,Static'
$ranges = [uint32[]][BridgeVM.BvWinWatch].GetField('Ranges', $flags).GetValue($null)
$hooked = $false
for ($i = 0; $i -lt $ranges.Count; $i += 2) { if ($ranges[$i] -le 0x0020 -and 0x0020 -le $ranges[$i + 1]) { $hooked = $true } }
if (-not $hooked) { throw "SYSTEM_DESKTOPSWITCH is not hooked: $($ranges -join ',')" }
$null = [BridgeVM.BvWinWatch].GetMethod('OnEvent', $flags).Invoke($null, @([IntPtr]::Zero, [uint32]0x0020, [IntPtr]::Zero, 0, 0, [uint32]0, [uint32]0))
Expect 'WINCHANGED' 'a desktop switch (UAC, the lock screen)'
# The same classes as the list skips, but the taskbar, which the list reads on its own (ReadTaskbar).
$inventory = Get-Content -Raw (Join-Path $PSScriptRoot 'win-assets/bv-window-inventory.cs')
$skipped = [regex]::Match($inventory, 'SkippedClasses = \{([^}]*)\}').Groups[1].Value -replace '"Shell_TrayWnd",?', ''
$unlisted = [regex]::Match($source, 'Unlisted = \{([^}]*)\}').Groups[1].Value
$names = { param($text) @([regex]::Matches($text, '"([^"]+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object) -join ',' }
if ((& $names $skipped) -cne (& $names $unlisted) -or (& $names $skipped) -eq '') {
    throw "the watch's unlisted classes ($(& $names $unlisted)) are not the list's skipped classes ($(& $names $skipped))"
}
# A move= frame is narrowed to the window region as the list's row is (bv-window-inventory.cs SeenFrame): Quick
# Settings is a 384x936 window whose region is its lower 355 rows, and an app window with a region loses its outer rect.
$seen = [BridgeVM.BvWinWatch].GetMethod('Seen', $flags)
if ($null -eq $seen) { throw 'the window watch does not narrow frames to the window region' }
function Seen([int[]]$frame, [int]$kind, [int[]]$window, [int[]]$box) { ($seen.Invoke($null, @($frame, $kind, $window, $box))) -join ',' }
$quick = Seen @(1536, 0, 384, 936) 3 @(1536, 0, 1920, 936) @(0, 581, 384, 936)
if ($quick -ne '1536,581,384,355') { throw "Quick Settings region: got $quick" }
$app = Seen @(200, 200, 600, 400, 193, 200, 614, 407) 3 @(193, 200, 807, 607) @(7, 0, 607, 300)
if ($app -ne '200,200,600,300') { throw "app window region: got $app, want the narrowed frame without its outer rect" }
foreach ($kind in 0, 1) {
    $plain = Seen @(200, 200, 600, 400, 193, 200, 614, 407) $kind @(193, 200, 807, 607) @(0, 0, 614, 407)
    if ($plain -ne '200,200,600,400,193,200,614,407') { throw "region kind $kind changed the frame: $plain" }
}
$whole = Seen @(200, 200, 600, 400, 193, 200, 614, 407) 2 @(193, 200, 807, 607) @(0, 0, 614, 407)
if ($whole -ne '200,200,600,400,193,200,614,407') { throw "a region over the whole window changed the frame: $whole" }
Write-Output 'PASS: window watch notices: move= tokens per moved window as WINLIST frames (outer= when the window rect differs), plain WINCHANGED for any other change, bounded (C# 5, model frames)'

# Whether Windows shows a pointer (BvClipWatch.LookAtPointer): told once per change, and again to a new host.
Add-Type -TypeDefinition 'namespace BridgeVM { public static class PointerModel { public static bool Shows = true; } }'
$watch = [BridgeVM.BvClipWatch]
$watch::PointerShows = [Func[bool]] { [BridgeVM.PointerModel]::Shows }
$private = [Reflection.BindingFlags]'NonPublic, Static'
$pending = $watch.GetField('pointerPending', $private)
function Look { [void]$watch.GetMethod('LookAtPointer', $private).Invoke($null, @()); $news = $pending.GetValue($null); $pending.SetValue($null, $false); $news }
if (-not (Look) -or $watch::TakePointer() -cne 'POINTER 1') { throw 'the first look tells the host' }
if (Look) { throw 'an unchanged pointer was told again' }
[BridgeVM.PointerModel]::Shows = $false
if (-not (Look) -or $watch::TakePointer() -cne 'POINTER 0') { throw 'a hidden pointer was not told' }
Write-Output 'PASS: a pointer notice per change'
