# Resident WINLIST companion: no PowerShell callback crosses the native boundary.
# WIN <hwnd> <pid> <x> <y> <w> <h> <b64(utf8 title)> [min=1] [fg=1] [exe=<b64(utf8 exe name)>] [own=<hwnd>]
# [pop=1] [bar=1] [outer=<x>,<y>,<w>,<h>] [resize=1], one per app window, owned window (own=, the app window it
# belongs to) or popup (pop=1, a menu or drop-down list) in z-order, front first; readers ignore trailing tokens they
# do not know.
# outer= is the window rect around the visible frame (Windows' invisible resize border), only when they differ.
# A pop=1 row without own= is an open shell flyout (Start, Search, Quick Settings), the foreground window, first;
# with bar=1 it is the taskbar, listed while Windows shows it. resize=1: an app window the Mac may resize too.
function ConvertTo-BvWindowInventoryLines {
    param([object[]]$Rows)
    $ErrorActionPreference = 'Stop'
    if ($null -eq $Rows -or $Rows.Count -gt 4096) { throw 'Invalid window inventory size' }
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $handles = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $lines = [Collections.Generic.List[string]]::new()
    [long]$wireBytes = 7 # WINEND plus LF, even for an empty inventory.
    foreach ($row in $Rows) {
        if ($null -eq $row) { throw 'Null window record' }
        $handle = [string]$row.Handle
        [uint64]$number = 0
        if ($handle -cnotmatch '^[1-9][0-9]{0,19}$' -or
            -not [uint64]::TryParse($handle, [ref]$number) -or
            $number.ToString($culture) -cne $handle -or -not $handles.Add($handle)) {
            throw 'Invalid or duplicate window handle'
        }
        [uint32]$wpid = 0
        if (-not [uint32]::TryParse([string]$row.ProcessId, [ref]$wpid) -or $wpid -eq 0) {
            throw 'Invalid window process ID'
        }
        $bounds = [Collections.Generic.List[string]]::new()
        foreach ($name in @('X', 'Y', 'Width', 'Height')) {
            [int]$value = 0
            if (-not [int]::TryParse([string]$row.$name, [Globalization.NumberStyles]::Integer,
                    $culture, [ref]$value) -or ($name -in @('Width', 'Height') -and $value -le 0)) {
                throw 'Invalid window bounds'
            }
            $bounds.Add($value.ToString($culture))
        }
        # Ordinal: -eq is a culture compare that takes a title of only U+FEFF or U+200B for an empty one.
        if ([string]::IsNullOrEmpty([string]$row.Title)) { throw 'Empty window title' }
        $title = [Convert]::ToBase64String($utf8.GetBytes([string]$row.Title))
        $line = 'WIN ' + $handle + ' ' + $wpid.ToString($culture) + ' ' +
            [string]::Join(' ', $bounds.ToArray()) + ' ' + $title
        if ($row.Minimized) { $line += ' min=1' }
        if ($row.Foreground) { $line += ' fg=1' }
        if ($row.Exe) { $line += ' exe=' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$row.Exe)) }
        if ($row.Owner) {
            if ([string]$row.Owner -cnotmatch '^[1-9][0-9]{0,19}$') { throw 'Invalid window owner' }
            $line += ' own=' + [string]$row.Owner
        }
        if ($row.Popup) { $line += ' pop=1' }
        if ($row.Bar) { $line += ' bar=1' }
        if ($row.OuterWidth -gt 0 -and $row.OuterHeight -gt 0) {
            $outer = [string]::Join(',', @(foreach ($name in @('OuterX', 'OuterY', 'OuterWidth', 'OuterHeight')) {
                ([int]$row.$name).ToString($culture) }))
            if ($outer -cne [string]::Join(',', $bounds.ToArray())) { $line += ' outer=' + $outer }
        }
        if ($row.Resizable) { $line += ' resize=1' }
        $wireBytes += $line.Length + 1 # The complete line is ASCII; LF is one byte.
        if ($wireBytes -gt 4194304) { throw 'Window inventory wire budget exceeded' }
        $lines.Add($line)
    }
    return $lines.ToArray()
}
function Get-BvWindowInventoryType {
    $ErrorActionPreference = 'Stop'
    if (-not ('BridgeVM.NativeWindowInventory' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'bv-window-inventory.cs') -ErrorAction Stop
    }
    return [BridgeVM.NativeWindowInventory]
}
# Keep the typed locals out of the resident loop: its file drop target is a path.
function Invoke-BvWindowFocus([string]$Request) {
    $ErrorActionPreference = 'Stop'
    [long]$target = 0; [uint32]$wpid = 0
    if ($Request -cnotmatch '\Afocus:([1-9][0-9]{0,18}):([1-9][0-9]{0,9}):[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z' -or
        -not [long]::TryParse($Matches[1], [ref]$target) -or -not [uint32]::TryParse($Matches[2], [ref]$wpid)) { return $false }
    $inventory = Get-BvWindowInventoryType
    return $inventory::FocusListed($target, $wpid)
}
# The resident never loads the desktop user's code. It offers a single request
# to a separately started, unprivileged observer in this interactive session.
function Read-BvButtonBytes($Pipe, [int]$Count, $Clock) {
    $buffer = [byte[]]::new($Count)
    $offset = 0
    while ($offset -lt $Count) {
        $remaining = 8500 - [int]$Clock.ElapsedMilliseconds
        if ($remaining -le 0) { throw 'timeout' }
        $read = $Pipe.ReadAsync($buffer, $offset, $Count - $offset)
        if (!$read.Wait($remaining) -or $read.Result -le 0) { throw 'incomplete' }
        if ($Clock.ElapsedMilliseconds -ge 8500) { throw 'timeout' }
        $offset += $read.Result
    }
    return ,$buffer
}
function Read-BvButtonReply($Pipe, $Clock) {
    $length = [BitConverter]::ToUInt32((Read-BvButtonBytes $Pipe 4 $Clock), 0)
    if ($length -lt 1 -or $length -gt 24576) { throw 'size' }
    $data = Read-BvButtonBytes $Pipe $length $Clock
    $text = [Text.Encoding]::ASCII.GetString($data)
    if ($text -cmatch '[^A-Za-z0-9+/= \n-]') { throw 'wire' }
    return $text
}
function Request-BvButtonRows([string]$Request) {
    $ErrorActionPreference = 'Stop'
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    if ($session -le 0) { throw 'desktop' }
    $acl = [IO.Pipes.PipeSecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $network = [Security.Principal.SecurityIdentifier]::new('S-1-5-2')
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl.AddAccessRule([IO.Pipes.PipeAccessRule]::new($network, 'FullControl', 'Deny'))
    $acl.AddAccessRule([IO.Pipes.PipeAccessRule]::new($user, 'ReadWrite, ReadPermissions', 'Allow'))
    $pipe = [IO.Pipes.NamedPipeServerStream]::new(('BridgeVM.Buttons.v1.' + $session),
        'InOut', 1, 'Byte', 'Asynchronous', 4096, 4096, $acl)
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        if (!$pipe.WaitForConnectionAsync().Wait(1200) -or
            ![BridgeVM.NativeWindowInventory]::LocalObserver($pipe.SafePipeHandle, $session)) { throw 'observer' }
        $line = [Text.Encoding]::ASCII.GetBytes($Request + [char]10)
        if (!$pipe.WriteAsync($line, 0, $line.Length).Wait(500)) { throw 'write' }
        return Read-BvButtonReply $pipe $clock
    } finally { $pipe.Dispose() }
}
function Get-BvButtonFrame([string]$Handle, [uint32]$Owner) {
    $inventory = Get-BvWindowInventoryType
    $front = @($inventory::Enumerate() | Where-Object Foreground)
    if ($front.Count -ne 1) { throw 'foreground' }
    $row = $front[0]
    if ($row.Handle -cne $Handle -or $row.ProcessId -ne $Owner -or $row.Minimized -or $row.Popup -or $row.Bar) { throw 'target' }
    if (!('BridgeVM.SecondDisplay' -as [type])) { [void](Get-InputCapabilities ([string][guid]::NewGuid())) }
    $primary = [BridgeVM.SecondDisplay]::CurrentPrimary()
    if (!$primary -or $primary[0] -ne 1 -or $row.X -lt 0 -or $row.Y -lt 0 -or
        $row.X + $row.Width -gt $primary[1] -or $row.Y + $row.Height -gt $primary[2]) { throw 'display' }
    return (@($row.X, $row.Y, $row.Width, $row.Height) -join ' ')
}
function Get-BvButtons([string]$Request) {
    $ErrorActionPreference = 'Stop'
    try {
        [long]$target = 0; [uint32]$owner = 0
        if ($Request -cnotmatch '\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12} ([1-9][0-9]{0,18}) ([1-9][0-9]{0,9})\z' -or
            ![long]::TryParse($Matches[1], [ref]$target) -or ![uint32]::TryParse($Matches[2], [ref]$owner)) { throw 'request' }
        $before = Get-BvButtonFrame $target $owner
        $reply = Request-BvButtonRows $Request
        if ($reply -isnot [string] -or !$reply.StartsWith("BVCONTROLS1 $Request $before ", [StringComparison]::Ordinal) -or
            (Get-BvButtonFrame $target $owner) -cne $before) { throw 'changed' }
        # The host independently validates every row before recording or exposing any of them.
        return @{ Exit = 0; Out = $reply }
    } catch { return @{ Exit = 1; Out = 'BVCONTROLS1 unavailable' } }
}

function Get-BvWindowInventoryLines {
    $ErrorActionPreference = 'Stop'
    $inventory = Get-BvWindowInventoryType
    $rows = @($inventory::Enumerate())
    ConvertTo-BvWindowInventoryLines -Rows $rows
}
