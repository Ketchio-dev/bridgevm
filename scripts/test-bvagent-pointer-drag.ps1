param([ValidateSet('current', 'no-drag')][string]$Mode = 'current')
$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot 'win-assets'
$id = '12345678-1234-1234-1234-123456789abc'
if ($Mode -eq 'no-drag') {
    # A fresh process models a resident pointer module from before drags.
    $source = [IO.File]::ReadAllText((Join-Path $root 'bvagent-pointer-input.cs'))
    if (-not $source.Contains('BuildDrag(') -or -not $source.Contains('middleclick|drag)')) { throw 'missing drag builder' }
    $old = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString() + '.cs')
    try {
        [IO.File]::WriteAllText($old, $source.Replace('BuildDrag(', 'BuildUnsupported(').Replace('middleclick|drag)', 'middleclick)'))
        Add-Type -Path (Join-Path $root 'bvagent-unicode-input.cs'),(Join-Path $root 'bvagent-key-input.cs'),$old
    } finally { Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue }
} elseif (-not ('BridgeVM.BvUnicodeInput' -as [type])) {
    Add-Type -Path (Join-Path $root 'bvagent-unicode-input.cs'),(Join-Path $root 'bvagent-key-input.cs'),(Join-Path $root 'bvagent-pointer-input.cs')
}
. (Join-Path $root 'bvagent-input.ps1')
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'bvagent.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw 'agent parse failure' }
$definition = $ast.Find({ param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-InputCapabilities'
}, $true)
. ([scriptblock]::Create($definition.Extent.Text))
$advertised = (Get-InputCapabilities $id).Out.Split("`n")
if (-not $advertised[0].StartsWith("BVINPUT_CAPS $id 3 ")) { throw 'base capabilities lost' }
if (($advertised -ccontains "BVINPUT_POINTER $id DRAG") -ne ($Mode -eq 'current')) { throw "wrong drag marker: $Mode" }

$primary = [BridgeVM.BvUnicodeInput]::PrimaryScreen
$script:screen = [int[]](1, 1280, 800)
[BridgeVM.BvUnicodeInput]::PrimaryScreen = [Func[int[]]] { , $script:screen }
# Record each SendInput stand-in call. $script:refuse names the calls (from 1) Windows takes nothing from.
$sender = [BridgeVM.BvUnicodeInput+Sender] {
    param($events)
    if ($events.Length -ne 1) { throw 'a drag must send its events one at a time' }
    $script:sent += ,@($events[0].Data.Mouse.Flags, $events[0].Data.Mouse.X, $events[0].Data.Mouse.Y)
    if ($script:refuse -contains $script:sent.Count) { return [uint32]0 }
    if ($script:broken -contains $script:sent.Count) { throw 'mock-send-failure' }
    return [uint32]1
}
function Drag([string]$Command, [int[]]$Refuse = @(), [int[]]$Broken = @()) {
    $script:sent = @(); $script:waits = @(); $script:refuse = $Refuse; $script:broken = $Broken
    try { return [string][BridgeVM.BvUnicodeInput]::InsertPointer($Command, $sender) }
    catch { return $_.Exception.InnerException.Message }
}
function Flags { return ($script:sent | ForEach-Object { $_[0] }) -join ',' }
$drag = 'drag:1280x800/16384x16384,24576x8192'
if ($Mode -eq 'no-drag') {
    [void](Drag $drag)
    if ($script:sent.Count -ne 0) { throw 'an older module sent part of a drag' }
    Write-Output 'PASS: an older pointer module neither advertises nor sends a drag'
    return
}

$wait = [BridgeVM.BvUnicodeInput]::DragWait
[BridgeVM.BvUnicodeInput]::DragWait = [Action[int]] { param($ms) $script:waits += $ms }
$moves = ',32769' * 12
$result = Drag $drag
if ($result -cne '14' -or (Flags) -cne "32771$moves,32773") { throw "drag order: $result $(Flags)" }
$start = [BridgeVM.BvUnicodeInput]::BuildPointer('move:16384x16384')[0].Data.Mouse
$end = [BridgeVM.BvUnicodeInput]::BuildPointer('move:24576x8192')[0].Data.Mouse
if ($script:sent[0][1] -ne $start.X -or $script:sent[0][2] -ne $start.Y) { throw 'drag start' }
foreach ($i in 12, 13) { if ($script:sent[$i][1] -ne $end.X -or $script:sent[$i][2] -ne $end.Y) { throw 'drag end' } }
foreach ($i in 1..12) {
    if ($script:sent[$i][1] -le $script:sent[$i - 1][1] -or $script:sent[$i][2] -ge $script:sent[$i - 1][2]) { throw "drag path: $i" }
}
# Every move is followed by time for the app to see it, and all of it is short.
$total = ($script:waits | Measure-Object -Sum).Sum
if ($script:waits.Count -ne 13 -or ($script:waits | Where-Object { $_ -le 0 }) -or $total -gt 500) { throw "drag pacing: $($script:waits)" }

# A failed move stops the drag and still lifts the button once, where the pointer is.
foreach ($at in 2, 7, 13) {
    foreach ($broken in $false, $true) {
        $result = if ($broken) { Drag $drag @() @($at) } else { Drag $drag @($at) }
        if ($result -cne 'pointer-drag-incomplete' -or (Flags) -cne ('32771' + ',32769' * ($at - 1) + ',4')) { throw "failed move ${at}: $result $(Flags)" }
    }
}
# Windows took no press, so there is nothing to release.
$result = Drag $drag @(1)
if ($result -clike 'pointer-drag*' -or (Flags) -cne '32771') { throw "refused press: $result $(Flags)" }
# Only the release is repeated: a second one can't add a click. Give up after three.
if ((Drag $drag @(14)) -cne '14' -or (Flags) -cne "32771$moves,32773,4") { throw 'release was not retried' }
if ((Drag $drag @(14, 15, 16)) -cne 'pointer-drag-held' -or $script:sent.Count -ne 16) { throw "stuck button: $(Flags)" }
if ((Drag $drag @(5, 6, 7, 8)) -cne 'pointer-drag-held' -or (Flags) -cne '32771,32769,32769,32769,32769,4,4,4') { throw 'stuck button after a failed move' }
# A stalled guest doesn't resume the drag late.
[BridgeVM.BvUnicodeInput]::DragWait = [Action[int]] { param($ms) if ($script:sent.Count -eq 4) { [Threading.Thread]::Sleep(1600) } }
if ((Drag $drag) -cne 'pointer-drag-incomplete' -or (Flags) -cne '32771,32769,32769,32769,4') { throw "late drag: $(Flags)" }
[BridgeVM.BvUnicodeInput]::DragWait = $wait

# The start is guarded like a click; nothing is pressed once a check fails.
$targeted = $drag + '@123:456:100,200,700,500'
$script:hits = @(); $script:allow = $true
[BridgeVM.BvUnicodeInput]::WindowHit = [Func[string,int,int,bool]] {
    param($target, $x, $y) $script:hits += "$target $x,$y"; return $script:allow
}
if ((Drag $targeted) -cne '14' -or ($script:hits -join ';') -cne '123:456:100,200,700,500 640,400') { throw "window start: $($script:hits)" }
$script:allow = $false
if ((Drag $targeted) -cne 'pointer-input-window' -or $script:sent.Count -ne 0) { throw 'covered start was dragged' }
foreach ($layout in @(@(2, 1280, 800), @(1, 1281, 800), @(1, 1280, 799))) {
    $script:screen = [int[]]$layout
    if ((Drag $drag) -cne 'pointer-input-display' -or $script:sent.Count -ne 0) { throw "drag on another display: $layout" }
}
$script:screen = [int[]](1, 1280, 800)
foreach ($bad in 'drag:1x2,3x4', 'drag:1x2', 'drag:2/1x2,3x4', 'drag:1280x800/1x2', 'drag:1280x800/1x2,1x2', 'drag:1280x800/1x2,3x4,5x6',
    'drag:1280x800/1x2,32768x0', 'drag:1280x800/1x2,3x4:c', 'drag:1280x800/01x2,3x4', 'click:1280x800/1x2,3x4', 'drag:1280x800/1x2,3x4@',
    "drag:1280x800/1x2,3x4`n") {
    [void](Drag $bad)
    if ($script:sent.Count -ne 0) { throw "invalid drag was sent: $bad" }
}
# The real request path binds the native window check for a drag as well.
[BridgeVM.BvUnicodeInput]::WindowHit = $null
if (-not ('BridgeVM.NativeWindowInventory' -as [type])) { Add-Type -Path (Join-Path $root 'bv-window-inventory.cs') }
$script:calls = 0
$payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('drag:1280x800/1x1,9x9@0:0:0,0,1,1'))
$reply = Invoke-UnicodeInput "$id $payload" { $script:calls++; return [uint32]14 } $false $true
if ($null -eq [BridgeVM.BvUnicodeInput]::WindowHit -or $reply.Exit -eq 0 -or $script:calls -ne 0) { throw 'drag request skipped the window check' }
$payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($drag))
foreach ($count in 0, 1, 13, 14, 15) {
    $script:calls = 0; $script:count = [uint32]$count
    $reply = Invoke-UnicodeInput "$id $payload" { $script:calls++; return $script:count } $false $true
    if ($script:calls -ne 1 -or ($reply.Out -ceq "BVINPUT_INSERTED $id 14") -ne ($count -eq 14)) { throw "drag receipt: $count" }
}
# vmctl.py finds these reasons, quoted by PowerShell, at the end of the receipt.
[BridgeVM.BvUnicodeInput]::DragWait = [Action[int]] { param($ms) }
$windows = $sender  # Invoke-UnicodeInput has a $Sender of its own.
$native = { param($text) [BridgeVM.BvUnicodeInput]::InsertPointer($text, $windows) }
foreach ($case in @(@(14, 15, 16), 'pointer-drag-held'), @(@(3), 'pointer-drag-incomplete')) {
    $script:sent = @(); $script:broken = @(); $script:refuse = $case[0]
    $reply = Invoke-UnicodeInput "$id $payload" $native $false $true
    if ($reply.Exit -ne 1 -or -not $reply.Out.StartsWith("BVINPUT_FAILED $id ") -or -not $reply.Out.EndsWith('"' + $case[1] + '"')) { throw "drag reason: $($reply.Out)" }
}
$script:screen = [int[]](2, 1280, 800)
$reply = Invoke-UnicodeInput "$id $payload" $native $false $true
if (-not $reply.Out.EndsWith('"pointer-input-display"')) { throw "display reason: $($reply.Out)" }
[BridgeVM.BvUnicodeInput]::DragWait = $wait
[BridgeVM.BvUnicodeInput]::WindowHit = $null
[BridgeVM.BvUnicodeInput]::PrimaryScreen = $primary
& (Get-Process -Id $PID).Path -NoProfile -File $PSCommandPath -Mode no-drag
if ($LASTEXITCODE -ne 0) { throw 'older pointer module check failed' }
Write-Output 'PASS: paced drag, guarded start, bounded hold, and a release after any failed move (no SendInput)'
