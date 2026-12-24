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
# WINICON's picture unpacks to what went in, and a window without one (none exists here) answers 'none'.
$pixels = [byte[]]::new(4 * [BridgeVM.WindowIcon]::Side * [BridgeVM.WindowIcon]::Side); $pixels[5] = 77
$unpacked = [IO.MemoryStream]::new()
$inflate = [IO.Compression.DeflateStream]::new([IO.MemoryStream]::new([BridgeVM.WindowIcon]::Pack($pixels)), [IO.Compression.CompressionMode]::Decompress)
$inflate.CopyTo($unpacked)
if ([Convert]::ToBase64String($unpacked.ToArray()) -cne [Convert]::ToBase64String($pixels)) { throw 'The icon changed on the way' }
$none = Get-BvWindowIcon 'x'
if ($none.Exit -ne 1 -or $none.Out -cne 'none') { throw 'A window without an icon' }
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
# Windows' foreground window takes the keys, so the list always has it: one it does not have goes first as a popup of
# no app window. Start, Search and Quick Settings are not in EnumWindows' walk; Windows Update's restart prompt
# (Shell_SystemDialog in PickerHost.exe) opens in a window band the walk leaves out; Edge's first-run page is an
# untitled popup before Edge has a window (all seen live). The desktop and the taskbars, or a window already listed,
# add nothing.
function With-Foreground([string]$handle, [string]$exe, [string]$class = 'Windows.UI.Core.CoreWindow') {
    $foreground = New-NativeRow $handle
    $foreground.Title = 'Start'; $foreground.Foreground = $true; $foreground.Exe = $exe
    $rows = [BridgeVM.InventoryWindow[]]@((New-NativeRow '42'), (New-NativeRow '43'))
    return @(ConvertTo-BvWindowInventoryLines -Rows ([BridgeVM.NativeWindowInventory]::WithForeground($rows, $foreground, $class)))
}
$apps = @('WIN 42 7 -10 20 300 180 b25l', 'WIN 43 7 -10 20 300 180 b25l')
$start = With-Foreground '50' 'StartMenuExperienceHost.exe'
$flyout = 'WIN 50 7 -10 20 300 180 U3RhcnQ= fg=1 exe=' +
    [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('StartMenuExperienceHost.exe')) + ' pop=1'
if (($start -join '|') -cne ((@($flyout) + $apps) -join '|')) {
    throw ('A foreground shell flyout is not a first pop=1 row without own=: ' + ($start -join ' | '))
}
foreach ($case in @(@('ShellHost.exe', 'ControlCenterWindow'), @('PickerHost.exe', 'Shell_SystemDialog'), @('msedge.exe', 'Chrome_WidgetWin_1'), @($null, 'Notepad'))) {
    $listed = @(With-Foreground '52' $case[0] $case[1])
    if ($listed.Count -ne 3 -or $listed[0] -cnotmatch '^WIN 52 .* fg=1( exe=\S+)? pop=1$') { throw "A foreground window the list lacks ($($case -join ' ')) is not a first pop=1 row" }
}
# The walk leaves out the same classes. The PseudoConsoleWindow a Windows Terminal window owns is shown but never
# drawn: layered without content, click-through, 16x16 at 0,0 (seen live as a Mac window under the menu bar and a
# "PseudoConsoleWindow" item in the Window menu).
# (The taskbar is a row of its own while shown, below.)
foreach ($case in @(@('51', 'Progman'), @('51', 'WorkerW'), @('51', 'Shell_TrayWnd'), @('51', 'Shell_SecondaryTrayWnd'),
        @('51', 'PseudoConsoleWindow'), @('42', 'Notepad'))) {
    if (((With-Foreground $case[0] 'explorer.exe' $case[1]) -join '|') -cne ($apps -join '|')) {
        throw ('The desktop, a taskbar, a pseudo console or an already listed foreground window changed the rows: ' + ($case -join ' '))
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
# A notification (toast) is a shown shell CoreWindow (ShellExperienceHost) in a window band EnumWindows leaves out, and
# not the foreground window (seen live): one the list lacks goes first as a popup of no app window; one already
# listed, or a full list, adds nothing. Another shell window adds nothing: Start's own window, over the whole screen,
# is still shown for a moment after Notepad has the keys again (seen live: a full-screen Mac window for ~240 ms).
$toast = New-NativeRow '131548'; $toast.Title = 'New notification'; $toast.Exe = 'ShellExperienceHost.exe'
$listedCenter = New-NativeRow '42'; $listedCenter.Foreground = $true; $listedCenter.Popup = $true; $listedCenter.Exe = 'ShellExperienceHost.exe'
$startScreen = New-NativeRow '65918'; $startScreen.Title = 'Start'; $startScreen.Width = 1920; $startScreen.Height = 936
$startScreen.Exe = 'StartMenuExperienceHost.exe'
$rows = [BridgeVM.InventoryWindow[]]@($listedCenter, (New-NativeRow '43'))
$withToast = @(ConvertTo-BvWindowInventoryLines -Rows ([BridgeVM.NativeWindowInventory]::WithNotifications($rows,
    [BridgeVM.InventoryWindow[]]@($startScreen, $toast, $listedCenter))))
$b64 = { param($text) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text)) }
$toastLine = 'WIN 131548 7 -10 20 300 180 ' + (& $b64 'New notification') + ' exe=' + (& $b64 'ShellExperienceHost.exe') + ' pop=1'
$centerLine = 'WIN 42 7 -10 20 300 180 b25l fg=1 exe=' + (& $b64 'ShellExperienceHost.exe') + ' pop=1'
if (($withToast -join '|') -cne (@($toastLine, $centerLine, 'WIN 43 7 -10 20 300 180 b25l') -join '|')) {
    throw ('A shown notification is not a first pop=1 row, or another shell window was added: ' + ($withToast -join ' | '))
}
# The clipboard history and emoji panel (Win+V, Win+.), the shell's untitled ApplicationFrameWindow, and the snap
# layouts (a PopupHost) are shown while Notepad keeps the keys, in the shell's window bands (seen live): read as
# Flyout, listed first the same way, in the shell's order. Another explorer.exe window that is not one adds nothing.
$panel = New-NativeRow '328322'; $panel.Title = 'ApplicationFrameWindow'; $panel.Exe = 'explorer.exe'; $panel.Flyout = $true
$layouts = New-NativeRow '66486'; $layouts.Title = 'PopupHost'; $layouts.Exe = 'explorer.exe'; $layouts.Flyout = $true
$explorer = New-NativeRow '65802'; $explorer.Title = 'ApplicationManager_ImmersiveShellWindow'; $explorer.Exe = 'explorer.exe'
$withPanel = @(ConvertTo-BvWindowInventoryLines -Rows ([BridgeVM.NativeWindowInventory]::WithNotifications(
    [BridgeVM.InventoryWindow[]]@(New-NativeRow '43'), [BridgeVM.InventoryWindow[]]@($explorer, $panel, $layouts))))
$panelLine = 'WIN 328322 7 -10 20 300 180 ' + (& $b64 'ApplicationFrameWindow') + ' exe=' + (& $b64 'explorer.exe') + ' pop=1'
$layoutsLine = 'WIN 66486 7 -10 20 300 180 ' + (& $b64 'PopupHost') + ' exe=' + (& $b64 'explorer.exe') + ' pop=1'
if (($withPanel -join '|') -cne (@($panelLine, $layoutsLine, 'WIN 43 7 -10 20 300 180 b25l') -join '|')) {
    throw ('A shown shell flyout is not a first pop=1 row, or another explorer window was added: ' + ($withPanel -join ' | '))
}
$full = [BridgeVM.InventoryWindow[]]@(1..4096 | ForEach-Object { New-NativeRow ([string](1000 + $_)) })
$fullShown = @([BridgeVM.NativeWindowInventory]::WithNotifications($full, [BridgeVM.InventoryWindow[]]@($toast)))
if ($fullShown.Count -ne 4096 -or $fullShown[0].Handle -cne '1001') { throw 'A notification overfilled a full list' }
# While Windows shows the taskbar (App Windows' Show Windows Taskbar) it is a row of its own, titled Taskbar: a popup of
# no app window marked bar=1, read by its class (once it has the keys, EnumWindows leaves it out: seen live).
$bar = New-NativeRow '65730'; $bar.Title = 'Taskbar'; $bar.Popup = $true; $bar.Bar = $true
$bar.X = 0; $bar.Y = 752; $bar.Width = 1280; $bar.Height = 48
$barLine = @(ConvertTo-BvWindowInventoryLines -Rows @($bar))[0]
if ($barLine -cne ('WIN 65730 7 0 752 1280 48 ' + (& $b64 'Taskbar') + ' pop=1 bar=1')) { throw "The taskbar row is not a pop=1 bar=1 row: $barLine" }
# A tray icon's menu belongs to no window: its app makes a hidden window of the menu's thread the foreground one, so
# the menu closes when a click lands elsewhere (seen live: a #32768 menu, and a WinForms ContextMenuStrip with its
# SysShadow, each listed by no rule). The foreground thread's popups the list lacks go first as popups of no app
# window, then the taskbar; one already listed, or a full list, adds nothing.
$menu = New-NativeRow '393800'; $menu.Title = '#32768'; $menu.Popup = $true
$owned = New-NativeRow '44'; $owned.Owner = '42'; $owned.Popup = $true
$withMenu = @(ConvertTo-BvWindowInventoryLines -Rows ([BridgeVM.NativeWindowInventory]::WithPopups(
    [BridgeVM.InventoryWindow[]]@((New-NativeRow '42'), $owned), [BridgeVM.InventoryWindow[]]@($menu, $owned, $bar))))
$menuLine = 'WIN 393800 7 -10 20 300 180 ' + (& $b64 '#32768') + ' pop=1'
if (($withMenu -join '|') -cne (@($menuLine, $barLine, 'WIN 42 7 -10 20 300 180 b25l', 'WIN 44 7 -10 20 300 180 b25l own=42 pop=1') -join '|')) {
    throw ('A tray menu and the taskbar are not first pop=1 rows, or a listed popup was added again: ' + ($withMenu -join ' | '))
}
if (@([BridgeVM.NativeWindowInventory]::WithPopups($full, [BridgeVM.InventoryWindow[]]@($menu))).Count -ne 4096) { throw 'A tray menu overfilled a full list' }
# A list at MaxRows (4096, as the formatter and the host count) has no room for the flyout: it is left out rather than
# the whole list refused. One row fewer has room.
$open = New-NativeRow '50'; $open.Foreground = $true; $open.Exe = 'StartMenuExperienceHost.exe'
foreach ($count in @(4095, 4096)) {
    $full = [BridgeVM.InventoryWindow[]]@(1..$count | ForEach-Object { New-NativeRow ([string](1000 + $_)) })
    $listed = @(ConvertTo-BvWindowInventoryLines -Rows ([BridgeVM.NativeWindowInventory]::WithForeground($full, $open, 'Windows.UI.Core.CoreWindow')))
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
# resize=1: an app window the Mac may resize too (Window > Move & Resize), one with a sizing border (WS_THICKFRAME)
# in its restored state; not a dialog of fixed size, a popup, nor a minimized or maximized window.
$first.Resizable = $true
$sized = @(ConvertTo-BvWindowInventoryLines -Rows @($first))[0]
if ($sized -cne 'WIN 42 7 -10 20 300 180 b25l outer=-17,20,314,187 resize=1') { throw "No resize=1 token: $sized" }
$first.Resizable = $false
foreach ($case in @(@($true, 0x00CF0000, $false, $false, $true), @($true, 0x00C80000, $false, $false, $false),
        @($false, 0x00CF0000, $false, $false, $false), @($true, 0x00CF0000, $true, $false, $false),
        @($true, 0x00CF0000, $false, $true, $false))) {
    $got = [BridgeVM.NativeWindowInventory]::Resizable($case[0], $case[1], $case[2], $case[3])
    if ($got -ne $case[4]) { throw "Resizable(app $($case[0]), style $($case[1]), min $($case[2]), max $($case[3])): $got" }
}
# A window region narrows what is seen of a window (Quick Settings: a 384x936 window whose region box is its lower
# 355 rows, seen live); NULLREGION (Search, while shown), no region (a toast) or a box off the frame leaves the frame.
$seen = { param($kind, $box) ([BridgeVM.NativeWindowInventory]::SeenFrame([int[]](1536, 0, 1920, 936), [int[]](1536, 0, 1920, 936), $kind, [int[]]$box)) -join ',' }
foreach ($case in @(@(2, @(0, 581, 384, 936), '1536,581,1920,936'), @(3, @(0, 581, 384, 936), '1536,581,1920,936'),
        @(1, @(-531, -46, -531, -46), '1536,0,1920,936'), @(0, @(0, 0, 0, 0), '1536,0,1920,936'), @(2, @(500, 0, 600, 10), '1536,0,1920,936'))) {
    $got = & $seen $case[0] $case[1]
    if ($got -cne $case[2]) { throw "Region kind $($case[0]) box $($case[1] -join ','): seen $got, want $($case[2])" }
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
# The taskbar's rule decides an app window, with an owner that is not shown counting as none: a WinForms or WPF
# window kept off the taskbar (ShowInTaskbar = false) is owned by a hidden window and was listed only while it had
# the keys. A shown owner, or a tool window, still makes no app window; WS_EX_APPWINDOW always does.
$taskbar = { param($exStyle, $shownOwner) [BridgeVM.NativeWindowInventory]::TaskbarWindow($exStyle, $shownOwner) }
if (-not (& $taskbar 0 $false)) { throw 'A window with only a hidden owner is no app window' }
if ((& $taskbar 0 $true) -or (& $taskbar 0x80 $false)) { throw 'An owned or tool window became an app window' }
if (-not (& $taskbar 0x40080 $true)) { throw 'WS_EX_APPWINDOW no longer makes an app window' }
Write-Output 'PASS: shipped C# row declarations and the shell flyout row match wire; no native enumeration or resident-agent proof'
