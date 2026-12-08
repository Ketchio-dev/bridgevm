$ErrorActionPreference = 'Stop'
# Another contract test in this session may have compiled the agent's types already: run in a fresh process.
if ('BridgeVM.BvWinWatch' -as [type]) {
    & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    if ($LASTEXITCODE -ne 0) { throw "window watch contract failed in a fresh process ($LASTEXITCODE)" }
    return
}
# The window watch's notice (BvWinWatch.TakeNotice, bvagent.ps1) as the agent compiles it, C# 5 on PowerShell 7,
# with a model of the windows' frames in the same assembly: no window hooks and no native calls, so it runs on
# the Mac too. Moves only: WINCHANGED move=<hwnd>,<x>,<y>,<w>,<h> per window; anything else: a plain WINCHANGED.
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'win-assets/bvagent.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw 'agent parse failure' }
$source = $ast.Find({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and
    $n.Left.Extent.Text -ceq '$script:BvClipWatchSource' }, $true).Right.Expression.Value
$model = @'
namespace BridgeVM {
    public static class FrameModel {
        public static System.Collections.Generic.Dictionary<long, int[]> Frames = new System.Collections.Generic.Dictionary<long, int[]>();
        public static void Install() { BvWinWatch.ReadFrame = Read; }
        static int[] Read(System.IntPtr hwnd) { int[] frame; return Frames.TryGetValue(hwnd.ToInt64(), out frame) ? frame : null; }
    }
}
'@
if ($PSVersionTable.PSEdition -eq 'Core') { Add-Type -TypeDefinition ($source + "`n" + $model) -CompilerOptions '/langversion:5' -ErrorAction Stop }
else { Add-Type -TypeDefinition ($source + "`n" + $model) -ErrorAction Stop }
[BridgeVM.FrameModel]::Install()
$frames = [BridgeVM.FrameModel]::Frames
$frames[42] = [int[]](-8, 20, 300, 200); $frames[43] = [int[]](0, 0, 10, 10)
$move = 0x800B; $show = 0x8002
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
foreach ($hwnd in 100..107) { $frames[$hwnd] = [int[]]($hwnd, 1, 2, 3) }
foreach ($hwnd in 100..107) { Note $move $hwnd }
Expect ((@('WINCHANGED') + @(100..107 | ForEach-Object { "move=$_,$_,1,2,3" })) -join ' ') "$([BridgeVM.BvWinWatch]::MaxMoves) windows"
foreach ($hwnd in 100..107) { Note $move $hwnd }
Note $move 42
Expect 'WINCHANGED' 'more windows than MaxMoves: list again'
Write-Output 'PASS: window watch notices: move= tokens per moved window as WINLIST frames, plain WINCHANGED for any other change, bounded (C# 5, model frames)'
