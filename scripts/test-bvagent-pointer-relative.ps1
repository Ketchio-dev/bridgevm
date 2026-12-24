$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'test-bvagent-pointer-input.ps1')
# type/flags/x/y/data for each event; no position (0x8000) or move may come with a captured mouse's button or wheel.
foreach ($case in @(@('moveby:12,-7', '0/1/12/-7/0'), @('moveby:-32767,0', '0/1/-32767/0/0'),
    @('press:here', '0/2/0/0/0'), @('release:here', '0/4/0/0/0'), @('rightpress:here', '0/8/0/0/0'),
    @('middlerelease:here', '0/64/0/0/0'), @('forwardpress:here', '0/128/0/0/2'), @('releaseall:here', '0/84/0/0/0'),
    @('scrollunits:120,0@here', '0/2048/0/0/120'), @('scrollunits:1,2@here', '0/2048/0/0/1 0/4096/0/0/2'))) {
    $events = [BridgeVM.BvUnicodeInput]::BuildPointer($case[0])
    $got = ($events | ForEach-Object { $m = $_.Data.Mouse; "$($_.Type)/$($m.Flags)/$($m.X)/$($m.Y)/$($m.MouseData)" }) -join ' '
    if ($got -cne $case[1]) { throw ($case[0] + ' built ' + $got) }
}
$held = [BridgeVM.BvUnicodeInput]::BuildPointer('press:here:cs')
if ($held.Length -ne 5 -or $held[2].Data.Mouse.Flags -ne 2) { throw 'modifiers around a press without a position' }
foreach ($command in @('moveby:0,0', 'moveby:32768,0', 'moveby:1', 'moveby:1,2,3', 'moveby:01,2', 'moveby:+1,2', 'moveby:-0,1',
    'moveby:1x2', 'moveby:here', 'move:here', 'press:here ', 'press:herehere', "press:here`n", 'wheel:here', 'click:5@here')) {
    $rejected = $false
    try { $null = [BridgeVM.BvUnicodeInput]::BuildPointer($command) } catch { $rejected = $true }
    if (-not $rejected) { throw ('malformed relative input accepted: ' + $command) }
}
Write-Output 'PASS: relative moves, and buttons and wheel without a position (no SendInput)'
