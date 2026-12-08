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
$first.OuterX = -10; $first.OuterY = 20; $first.OuterWidth = 300; $first.OuterHeight = 180
if (@(ConvertTo-BvWindowInventoryLines -Rows @($first))[0] -cne 'WIN 42 7 -10 20 300 180 b25l') {
    throw 'A window rect equal to the visible frame changed the row'
}
$first.OuterX = -17; $first.OuterWidth = 314; $first.OuterHeight = 187
$bordered = @(ConvertTo-BvWindowInventoryLines -Rows @($first))[0]
if ($bordered -cne 'WIN 42 7 -10 20 300 180 b25l outer=-17,20,314,187') {
    throw "Shipped native window rect fields do not match the outer= wire token: $bordered"
}
foreach ($field in @('Width', 'Height')) {
    $bad = New-NativeRow '44'; $bad.$field = 0
    $seen = [Collections.Generic.List[string]]::new()
    $failed = $false
    try { ConvertTo-BvWindowInventoryLines -Rows @($first, $bad) | ForEach-Object { $seen.Add($_) } }
    catch { $failed = $true }
    if (-not $failed -or $seen.Count -ne 0) { throw 'Invalid native bounds leaked inventory rows' }
}
Write-Output 'PASS: shipped C# row declarations match wire; no native enumeration or resident-agent proof'
