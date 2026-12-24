$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot 'win-assets'
Add-Type -Path (Join-Path $root 'bvagent-unicode-input.cs'),(Join-Path $root 'bvagent-key-input.cs'),(Join-Path $root 'bvagent-pointer-input.cs')
$cases = @{
    'move' = '32769'; 'press' = '32771'; 'release' = '32773'
    'rightpress' = '32777'; 'rightrelease' = '32785'
    'click' = '32771,32773'; 'rightclick' = '32777,32785'; 'doubleclick' = '32771,32773,32771,32773'
}
foreach ($verb in $cases.Keys) {
    $events = [BridgeVM.BvUnicodeInput]::BuildPointer($verb + ':0x32767')
    $flags = ($events | ForEach-Object { $_.Data.Mouse.Flags }) -join ','
    if ($flags -cne $cases[$verb]) { throw "pointer flags/order mismatch: $verb" }
    foreach ($event in $events) {
        if ($event.Type -ne 0 -or $event.Data.Mouse.X -ne 0 -or $event.Data.Mouse.Y -ne 65535 -or
            $event.Data.Mouse.MouseData -ne 0 -or $event.Data.Mouse.Time -ne 0 -or $event.Data.Mouse.ExtraInfo -ne [UIntPtr]::Zero) {
            throw 'unexpected mouse event fields'
        }
    }
}
# `2/`: the second display's part of the whole desktop, here 1600x1000 right of (and 100 below) a 1280x800 primary.
[BridgeVM.BvUnicodeInput]::SecondPlace = [Func[int[]]] { , [int[]](1280, 100, 1600, 1000, 0, 0, 2880, 1100) }
foreach ($case in @(@('0x0', 1281, 101), @('32767x32767', 2879, 1099), @('16384x0', 2079, 101))) {
    $event = [BridgeVM.BvUnicodeInput]::BuildPointer('move:2/' + $case[0])[0]
    $x = [Math]::Floor($event.Data.Mouse.X * 2880 / 65536); $y = [Math]::Floor($event.Data.Mouse.Y * 1100 / 65536)
    if ($event.Data.Mouse.Flags -ne 0xC001 -or $x -ne $case[1] -or $y -ne $case[2]) { throw "second display $($case[0]): $x,$y" }
}
$events = [BridgeVM.BvUnicodeInput]::BuildPointer('scroll:-3@2/0x0')
if ($events[0].Data.Mouse.Flags -ne 0xC001 -or $events[1].Data.Mouse.Flags -ne 0x0800) { throw 'second display scroll' }
foreach ($bad in 'move:2/2/0x0', 'move:3/0x0', 'move:2/', 'wheel:2/1', '2/move:0x0', 'doubleclick:2/0x0') {
    $blocked = $false; try { [void][BridgeVM.BvUnicodeInput]::BuildPointer($bad) } catch { $blocked = $true }
    if (-not $blocked) { throw "second display accepted: $bad" }
}
# A screenshot command must still match when sent, not just when built for the receipt count.
$primary = [BridgeVM.BvUnicodeInput]::PrimaryScreen
$script:screen = [int[]](1, 1280, 800)
[BridgeVM.BvUnicodeInput]::PrimaryScreen = [Func[int[]]] { , $script:screen }
$script:sent = 0
$sender = [BridgeVM.BvUnicodeInput+Sender] { param($events) $script:sent++; return [uint32]$events.Length }
foreach ($verb in 'move', 'click', 'doubleclick', 'rightclick', 'middleclick') {
    $events = [BridgeVM.BvUnicodeInput]::BuildPointer($verb + ':1280x800/16384x32767')
    $plain = [BridgeVM.BvUnicodeInput]::BuildPointer($verb + ':16384x32767')
    if ($events.Length -ne $plain.Length) { throw "guarded event count: $verb" }
    for ($i = 0; $i -lt $events.Length; $i++) {
        if (-not $events[$i].Data.Mouse.Equals($plain[$i].Data.Mouse)) { throw "guarded event changed: $verb" }
    }
}
$click = 'click:1280x800/16384x16384'
if ([BridgeVM.BvUnicodeInput]::InsertPointer($click, $sender) -ne 2 -or $script:sent -ne 1) { throw 'guarded click batch' }
$targeted = $click + '@123:456:100,200,700,500'
$script:allow = $true
[BridgeVM.BvUnicodeInput]::WindowHit = [Func[string,int,int,bool]] {
    param($target, $x, $y)
    return ($script:allow -and $target -ceq '123:456:100,200,700,500' -and $x -eq 640 -and $y -eq 400)
}
foreach ($case in @(@($targeted, 2), @("double$targeted", 4))) {
    $script:sent = 0
    [void][BridgeVM.BvUnicodeInput]::BuildPointer($case[0])
    $script:allow = $false
    $blocked = $false
    try { [void][BridgeVM.BvUnicodeInput]::InsertPointer($case[0], $sender) } catch { $blocked = $_.Exception.Message.Contains('pointer-input-window') }
    if (-not $blocked -or $script:sent -ne 0) { throw 'window obscured between validation and insertion' }
    $script:allow = $true
    if ([BridgeVM.BvUnicodeInput]::InsertPointer($case[0], $sender) -ne $case[1] -or $script:sent -ne 1) { throw 'window click batch' }
}
$script:sent = 0
foreach ($bad in ($click + '@'), ($click + '@123:456:100,200,700,500:c'), ($click + '@123:457:100,200,700,500'),
    ($click + '@18446744073709551616:456:100,200,700,500'), 'press:1280x800/1x2', 'click:1280x800/1x2:c', 'move:2/1280x800/1x2', 'click:1280x800/2/1x2',
    'scroll:1@1280x800/1x2', 'click:1280x800/32768x0', 'move:01280x800/1x2') {
    $blocked = $false
    try { [void][BridgeVM.BvUnicodeInput]::InsertPointer($bad, $sender) } catch { $blocked = $true }
    if (-not $blocked) { throw "invalid guarded command accepted: $bad" }
}
[BridgeVM.BvUnicodeInput]::WindowHit = $null
$blocked = $false
try { [void][BridgeVM.BvUnicodeInput]::InsertPointer($targeted, $sender) } catch { $blocked = $true }
if (-not $blocked -or $script:sent -ne 0) { throw 'window check unavailable' }
foreach ($layout in @(@(2,1280,800), @(0,1280,800), @(1,1281,800), @(1,1280,799), @(1,0,0))) {
    $script:screen = [int[]](1, 1280, 800)
    [void][BridgeVM.BvUnicodeInput]::BuildPointer($click)
    $script:screen = [int[]]$layout
    $blocked = $false
    try { [void][BridgeVM.BvUnicodeInput]::InsertPointer($click, $sender) } catch { $blocked = $_.Exception.Message.Contains('pointer-input-display') }
    if (-not $blocked) { throw "guarded click accepted changed display: $layout" }
}
# QueryDisplayConfig also returns failure (no geometry) when multiple paths don't fit.
[BridgeVM.BvUnicodeInput]::PrimaryScreen = [Func[int[]]] { $null }
$blocked = $false
try { [void][BridgeVM.BvUnicodeInput]::InsertPointer($click, $sender) } catch { $blocked = $true }
if (-not $blocked -or $script:sent -ne 0) { throw 'rejected screenshot command reached sender' }
[BridgeVM.BvUnicodeInput]::PrimaryScreen = $primary
Write-Output 'PASS: screenshot moves and clicks require one matching primary display at send time (no SendInput)'
[BridgeVM.BvUnicodeInput]::SecondPlace = [Func[int[]]] { $null }
$blocked = $false; try { [void][BridgeVM.BvUnicodeInput]::BuildPointer('move:2/0x0') } catch { $blocked = $true }
if (-not $blocked) { throw 'a pointer for a display that is not there was accepted' }
$previous = -1
foreach ($coordinate in 0..32767) {
    $event = [BridgeVM.BvUnicodeInput]::BuildPointer(('move:{0}x{0}' -f $coordinate))[0]
    $value = $event.Data.Mouse.X
    if ($value -le $previous -or $value -gt 65535 -or $value -ne $event.Data.Mouse.Y) { throw 'coordinate mapping invalid' }
    $previous = $value
}
foreach ($ticks in @(-127, -1, 1, 127)) {
    $event = [BridgeVM.BvUnicodeInput]::BuildPointer(('wheel:{0}' -f $ticks))[0]
    $signed = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$event.Data.Mouse.MouseData), 0)
    if ($event.Data.Mouse.Flags -ne 2048 -or $signed -ne ($ticks * 120) -or
        $event.Type -ne 0 -or $event.Data.Mouse.X -ne 0 -or $event.Data.Mouse.Y -ne 0) { throw 'wheel encoding invalid' }
}
foreach ($bad in @('', 'move', 'MOVE:0x0', 'move:0x0:1', 'move:-1x0', 'move:32768x0', 'move:0x32768',
    'move:01x0', 'move:+1x0', 'move:0x 1', 'move:1.0x0', "move:0x0`n", 'move:0x0x0',
    'doubleclick:0x0:s', 'doubleclick:32768x0', 'doubleclick:1280x800/1x2:c',
    'wheel:0', 'wheel:128', 'wheel:-128', 'wheel:+1', 'wheel:01', "wheel:1`n",
    'wheel:1x0', 'wheel:9999999999999999999999', ('move:' + ('1' * 65)))) {
    $blocked = $false
    try { [BridgeVM.BvUnicodeInput]::BuildPointer($bad) | Out-Null } catch { $blocked = $true }
    if (-not $blocked) { throw "invalid pointer command accepted: $bad" }
}
Write-Output 'PASS: native pointer builder, all 32768 coordinates, button order and signed wheel (no SendInput)'
