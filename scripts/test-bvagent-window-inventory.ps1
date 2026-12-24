$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'win-assets/bvagent-window-inventory.ps1')
function New-Row([string]$handle = '42', [string]$title = 'one') {
    [pscustomobject]@{ Handle=$handle; ProcessId=7; X=-10; Y=20; Width=300; Height=180; Title=$title }
}
function Assert-True([bool]$value, [string]$message) { if (-not $value) { throw $message } }
function Expect-Rejected([object[]]$rows) {
    $seen = [Collections.Generic.List[string]]::new()
    $failed = $false
    try { ConvertTo-BvWindowInventoryLines -Rows $rows | ForEach-Object { $seen.Add($_) } }
    catch { $failed = $true }
    Assert-True $failed 'Invalid inventory was accepted'
    Assert-True ($seen.Count -eq 0) 'A partial inventory escaped before rejection'
}
$first = New-Row
$second = New-Row '43' ([string][char]0xd55c + [char]0xae00 + [char]0xd83d + [char]0xde42)
$lines = @(ConvertTo-BvWindowInventoryLines -Rows @($first, $second))
$encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($second.Title))
Assert-True ($lines.Count -eq 2) 'Same-process windows were collapsed'
Assert-True ($lines[0] -ceq 'WIN 42 7 -10 20 300 180 b25l') 'Field order changed'
Assert-True ($lines[1] -ceq ('WIN 43 7 -10 20 300 180 ' + $encoded)) 'Unicode bytes changed'
Assert-True (@(ConvertTo-BvWindowInventoryLines -Rows @()).Count -eq 0) 'Empty inventory failed'
$extras = New-Row '44'; $extras | Add-Member Minimized $true; $extras | Add-Member Foreground $true; $extras | Add-Member Exe 'notepad.exe'
Assert-True (@(ConvertTo-BvWindowInventoryLines -Rows @($extras))[0] -ceq 'WIN 44 7 -10 20 300 180 b25l min=1 fg=1 exe=bm90ZXBhZC5leGU=') 'Optional tokens changed'
# A dialog names the app window it belongs to; a menu or drop-down list is a popup of it too.
$dialog = New-Row '45'; $dialog | Add-Member Owner '42'
$menu = New-Row '46'; $menu | Add-Member Owner '42'; $menu | Add-Member Popup $true
$owned = @(ConvertTo-BvWindowInventoryLines -Rows @($menu, $dialog, $first))
Assert-True ($owned[0] -ceq 'WIN 46 7 -10 20 300 180 b25l own=42 pop=1') 'Popup tokens changed'
Assert-True ($owned[1] -ceq 'WIN 45 7 -10 20 300 180 b25l own=42') 'Owner token changed'
Assert-True ($owned[2] -ceq $lines[0]) 'An app window row changed'
# Windows' invisible resize border: the window rect around the visible frame, only when the two differ.
$bordered = New-Row '48'; $bordered | Add-Member OuterX (-17); $bordered | Add-Member OuterY 20
$bordered | Add-Member OuterWidth 314; $bordered | Add-Member OuterHeight 187
$flush = New-Row '49'; $flush | Add-Member OuterX (-10); $flush | Add-Member OuterY 20
$flush | Add-Member OuterWidth 300; $flush | Add-Member OuterHeight 180
$outer = @(ConvertTo-BvWindowInventoryLines -Rows @($bordered, $flush))
Assert-True ($outer[0] -ceq 'WIN 48 7 -10 20 300 180 b25l outer=-17,20,314,187') "Outer token changed: $($outer[0])"
Assert-True ($outer[1] -ceq 'WIN 49 7 -10 20 300 180 b25l') "A window rect equal to the visible frame changed the row: $($outer[1])"
foreach ($owner in @('0', '01', '42 43', '-1')) {
    $bad = New-Row '47'; $bad | Add-Member Owner $owner
    Expect-Rejected @($first, $bad)
}
Expect-Rejected $null
Expect-Rejected @($first, $first)
foreach ($handle in @('0', '-1', '01', '18446744073709551616', '42 43')) {
    Expect-Rejected @($first, (New-Row $handle))
}
foreach ($field in @('ProcessId', 'X', 'Y', 'Width', 'Height')) {
    foreach ($value in @('not-an-integer', '4294967296')) {
        $bad = New-Row '44'; $bad.$field = $value
        Expect-Rejected @($first, $bad)
    }
}
foreach ($field in @('ProcessId', 'Width', 'Height')) {
    $bad = New-Row '44'; $bad.$field = 0; Expect-Rejected @($first, $bad)
}
# Titles reach the formatter from NativeWindowInventory, which sends a lone surrogate as U+FFFD and cuts a long title
# (CleanTitle, test-bvagent-window-inventory-native-schema.ps1); one handed to it anyway is a bug, not a title.
foreach ($title in @('', ([string][char]0xd800), ('x' * 3145728))) {
    Expect-Rejected @($first, (New-Row '44' $title))
}
# A title of only an invisible character (U+FEFF, U+200B, U+200E) is a title: one such window ended App Windows,
# as the culture compare took it for an empty title and the whole list failed.
foreach ($code in @(0xfeff, 0x200b, 0x200e)) {
    $title = [string][char]$code
    $row = @(ConvertTo-BvWindowInventoryLines -Rows @($first, (New-Row '44' $title)))
    Assert-True ($row.Count -eq 2) "An invisible title U+$('{0:X4}' -f $code) failed the list"
    Assert-True ($row[1] -ceq ('WIN 44 7 -10 20 300 180 ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($title)))) 'Its bytes changed'
}
$many = @(1..4096 | ForEach-Object { New-Row ([string]$_) })
Assert-True (@(ConvertTo-BvWindowInventoryLines -Rows $many).Count -eq 4096) 'Row ceiling changed'
Expect-Rejected ($many + @(New-Row '4097'))
$savedCulture = [Threading.Thread]::CurrentThread.CurrentCulture
try {
    [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('fr-FR')
    Assert-True (@(ConvertTo-BvWindowInventoryLines -Rows @($first))[0] -ceq $lines[0]) 'Culture changed wire'
} finally { [Threading.Thread]::CurrentThread.CurrentCulture = $savedCulture }
# The second display's place rides on the first row once the app sized it (DISPLAY2), and never otherwise.
Add-Type 'namespace BridgeVM { public static class SecondDisplay { public static int[] Where; public static int[] Place() { return Where; } } }
public class InventoryModelRow { public string Handle = "42", Title = "one"; public uint ProcessId = 7; public int X = 1, Y = 2, Width = 3, Height = 4; }
public static class InventoryModel { public static object[] Enumerate() { var b = new InventoryModelRow(); b.Handle = "43"; return new object[] { new InventoryModelRow(), b }; } }'
function Get-BvWindowInventoryType { return [InventoryModel] }
[BridgeVM.SecondDisplay]::Where = [int[]](1440, 0, 1920, 1055, 0, 0, 3360, 1055)
Assert-True ((@(Get-BvWindowInventoryLines) -join '|') -ceq 'WIN 42 7 1 2 3 4 b25l|WIN 43 7 1 2 3 4 b25l') 'A place without a sized second display'
$script:BvDisplay2Sized = $true
Assert-True ((@(Get-BvWindowInventoryLines) -join '|') -ceq 'WIN 42 7 1 2 3 4 b25l d2=1440,0,1920,1055|WIN 43 7 1 2 3 4 b25l') 'The second display place'
[BridgeVM.SecondDisplay]::Where = $null
Assert-True (@(Get-BvWindowInventoryLines)[0] -ceq 'WIN 42 7 1 2 3 4 b25l') 'A detached second display has a place'
Write-Output 'PASS: complete bounded Coherence wire formatting (not resident-agent or live proof)'
