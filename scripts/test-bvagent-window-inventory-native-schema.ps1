$ErrorActionPreference = 'Stop'
$assets = Join-Path $PSScriptRoot 'win-assets'
# Windows PowerShell 5.1 compiles C# 5; PowerShell 7 proves the shipped source is C# 5 too.
if ($PSVersionTable.PSEdition -eq 'Core') { Add-Type -Path (Join-Path $assets 'bv-window-inventory.cs') -CompilerOptions '/langversion:5' -ErrorAction Stop }
else { Add-Type -Path (Join-Path $assets 'bv-window-inventory.cs') -ErrorAction Stop }
. (Join-Path $assets 'bvagent-window-inventory.ps1')
function New-NativeRow([string]$handle) {
    $row = [BridgeVM.InventoryWindow]::new()
    $row.Handle = $handle; $row.ProcessId = 7
    $row.X = -10; $row.Y = 20; $row.Width = 300; $row.Height = 180
    $row.Title = 'one'
    return $row
}
$first = New-NativeRow '42'; $second = New-NativeRow '43'
$second.X = 310; $second.Title = 'two'
$lines = @(ConvertTo-BvWindowInventoryLines -Rows @($first, $second))
if ($lines.Count -ne 2 -or $lines[0] -cne 'WIN 42 7 -10 20 300 180 b25l' -or
        $lines[1] -cne 'WIN 43 7 310 20 300 180 dHdv') {
    throw 'Shipped native row declarations do not match exact inventory wire'
}
$second.Minimized = $true; $second.Foreground = $true; $second.Exe = 'notepad.exe'
if (@(ConvertTo-BvWindowInventoryLines -Rows @($second))[0] -cne 'WIN 43 7 310 20 300 180 dHdv min=1 fg=1 exe=bm90ZXBhZC5leGU=') {
    throw 'Shipped native optional fields do not match the trailing wire tokens'
}
$second.Owner = '42'; $second.Popup = $true
if (@(ConvertTo-BvWindowInventoryLines -Rows @($second))[0] -cne 'WIN 43 7 310 20 300 180 dHdv min=1 fg=1 exe=bm90ZXBhZC5leGU= own=42 pop=1') {
    throw 'Shipped native owner fields do not match the own= and pop= wire tokens'
}
# Start, Search and Quick Settings are not in EnumWindows' walk; an open one is the foreground window and goes
# first as a popup of no app window. Any other foreground window the walk saw, or one already listed, adds nothing.
function With-Foreground([string]$handle, [string]$exe, [bool]$walked = $true) {
    $foreground = New-NativeRow $handle
    $foreground.Title = 'Start'; $foreground.Foreground = $true; $foreground.Exe = $exe
    $rows = [BridgeVM.InventoryWindow[]]@((New-NativeRow '42'), (New-NativeRow '43'))
    return @(ConvertTo-BvWindowInventoryLines -Rows ([BridgeVM.NativeWindowInventory]::WithShellFlyout($rows, $foreground, $walked)))
}
$apps = @('WIN 42 7 -10 20 300 180 b25l', 'WIN 43 7 -10 20 300 180 b25l')
$start = With-Foreground '50' 'StartMenuExperienceHost.exe'
$flyout = 'WIN 50 7 -10 20 300 180 U3RhcnQ= fg=1 exe=' +
    [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('StartMenuExperienceHost.exe')) + ' pop=1'
if (($start -join '|') -cne ((@($flyout) + $apps) -join '|')) {
    throw ('A foreground shell flyout is not a first pop=1 row without own=: ' + ($start -join ' | '))
}
if (@(With-Foreground '50' 'searchhost.EXE')[0] -cnotmatch '^WIN 50 .* pop=1$') { throw 'Shell host names are not case-insensitive' }
# Quick Settings on Windows 11 24H2: ControlCenterWindow in ShellHost.exe (seen live).
if (@(With-Foreground '50' 'ShellHost.exe')[0] -cnotmatch '^WIN 50 .* pop=1$') { throw 'Quick Settings (ShellHost.exe) is not a flyout' }
# A foreground window the walk did not see, from any process, goes first the same way: Windows Update's restart
# prompt (Shell_SystemDialog in PickerHost.exe, seen live) opens in a window band EnumWindows leaves out, and it
# takes the keys.
foreach ($exe in @('PickerHost.exe', $null)) {
    if (@(With-Foreground '52' $exe $false)[0] -cnotmatch '^WIN 52 .* fg=1( exe=\S+)? pop=1$') { throw "A foreground window outside the walk ($exe) is not a first pop=1 row" }
}
foreach ($case in @(@('51', 'notepad.exe'), @('51', $null), @('42', 'StartMenuExperienceHost.exe'))) {
    if (((With-Foreground $case[0] $case[1]) -join '|') -cne ($apps -join '|')) {
        throw ('A non-shell or already listed foreground window changed the rows: ' + ($case -join ' '))
    }
}
# While Windows shows another desktop (UAC's secure desktop, the lock screen) the whole screen, as the desktop window's
# row, goes first as a popup of no app window, like a flyout; no other desktop, or a full list, adds nothing.
$screen = New-NativeRow '65548'; $screen.Title = 'Windows secure desktop'; $screen.Foreground = $true; $screen.Popup = $true
$one = [BridgeVM.InventoryWindow[]]@((New-NativeRow '42'))
$shown = @(ConvertTo-BvWindowInventoryLines -Rows ([BridgeVM.NativeWindowInventory]::WithOtherDesktop($one, $screen)))
if ($shown.Count -ne 2 -or $shown[0] -cnotmatch '^WIN 65548 7 -10 20 300 180 \S+ fg=1 pop=1$' -or $shown[1] -cne 'WIN 42 7 -10 20 300 180 b25l') {
    throw ('Another desktop is not a first full-screen pop=1 row: ' + ($shown -join ' | '))
}
if (@(ConvertTo-BvWindowInventoryLines -Rows ([BridgeVM.NativeWindowInventory]::WithOtherDesktop($one, $null))).Count -ne 1) { throw 'No other desktop added a row' }
$full = [BridgeVM.InventoryWindow[]]@(1..4096 | ForEach-Object { New-NativeRow ([string](1000 + $_)) })
if (@([BridgeVM.NativeWindowInventory]::WithOtherDesktop($full, $screen)).Count -ne 4096) { throw 'Another desktop overfilled a full list' }
# A list at MaxRows (4096, as the formatter and the host count) has no room for the flyout: it is left out rather than
# the whole list refused. One row fewer has room.
$open = New-NativeRow '50'; $open.Foreground = $true; $open.Exe = 'StartMenuExperienceHost.exe'
foreach ($count in @(4095, 4096)) {
    $full = [BridgeVM.InventoryWindow[]]@(1..$count | ForEach-Object { New-NativeRow ([string](1000 + $_)) })
    $listed = @(ConvertTo-BvWindowInventoryLines -Rows ([BridgeVM.NativeWindowInventory]::WithShellFlyout($full, $open, $true)))
    $front = if ($count -lt 4096) { 'WIN 50 ' } else { 'WIN 1001 ' }
    if ($listed.Count -ne 4096 -or -not $listed[0].StartsWith($front)) {
        throw "$count windows and Start open: $($listed.Count) rows, first '$($listed[0])'"
    }
}
$first.OuterX = -10; $first.OuterY = 20; $first.OuterWidth = 300; $first.OuterHeight = 180
if (@(ConvertTo-BvWindowInventoryLines -Rows @($first))[0] -cne 'WIN 42 7 -10 20 300 180 b25l') {
    throw 'A window rect equal to the visible frame changed the row'
}
$first.OuterX = -17; $first.OuterWidth = 314; $first.OuterHeight = 187
$bordered = @(ConvertTo-BvWindowInventoryLines -Rows @($first))[0]
if ($bordered -cne 'WIN 42 7 -10 20 300 180 b25l outer=-17,20,314,187') {
    throw "Shipped native window rect fields do not match the outer= wire token: $bordered"
}
# An app can give its window any UTF-16 title (SetWindowTextW). The enumeration puts every title, and a class name
# standing in for one, through CleanTitle: a lone surrogate becomes U+FFFD and a title longer than MaxTitle is cut
# there between code points, so the odd window is listed and the rest of the list with it. (The formatter still
# rejects a lone surrogate it is handed: test-bvagent-window-inventory.ps1.)
$inventory = [BridgeVM.NativeWindowInventory]
$pair = [string][char]0xd83d + [char]0xde42
$titles = @(
    @(('Report ' + [char]0xd83d + ' draft - Word'), ('Report ' + [char]0xfffd + ' draft - Word')),
    @(('Dlg' + [char]0xdc00 + [char]0xd800), ('Dlg' + [char]0xfffd + [char]0xfffd)),
    @(('ok ' + $pair), ('ok ' + $pair)),
    @(('x' * 20000), ('x' * 16383)),
    @((('x' * 16382) + $pair + 'tail'), ('x' * 16382)),
    @((('x' * 16381) + $pair + 'tail'), (('x' * 16381) + $pair)))
$oddRows = [Collections.Generic.List[object]]::new(); $oddRows.Add((New-NativeRow '42'))
for ($i = 0; $i -lt $titles.Count; $i++) {
    $row = New-NativeRow ([string](60 + $i)); $row.Title = $inventory::CleanTitle($titles[$i][0]); $oddRows.Add($row)
}
$oddLines = @(ConvertTo-BvWindowInventoryLines -Rows $oddRows.ToArray())
if ($oddLines.Count -ne $titles.Count + 1 -or $oddLines[0] -cne 'WIN 42 7 -10 20 300 180 b25l') { throw 'An odd title cost the other rows' }
for ($i = 0; $i -lt $titles.Count; $i++) {
    $sent = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($oddLines[$i + 1] -split ' ')[7]))
    if ($sent -cne $titles[$i][1]) { throw "Odd title $i was not sent clean: $($sent.Length) units, ending '$($sent.Substring([Math]::Max(0, $sent.Length - 8)))'" }
}
foreach ($field in @('Width', 'Height')) {
    $bad = New-NativeRow '44'; $bad.$field = 0
    $seen = [Collections.Generic.List[string]]::new()
    $failed = $false
    try { ConvertTo-BvWindowInventoryLines -Rows @($first, $bad) | ForEach-Object { $seen.Add($_) } }
    catch { $failed = $true }
    if (-not $failed -or $seen.Count -ne 0) { throw 'Invalid native bounds leaked inventory rows' }
}
Write-Output 'PASS: shipped C# row declarations and the shell flyout row match wire; no native enumeration or resident-agent proof'
