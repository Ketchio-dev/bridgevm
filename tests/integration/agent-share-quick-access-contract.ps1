$ErrorActionPreference = 'Stop'
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$source = [IO.File]::ReadAllText((Join-Path $repo 'scripts/win-assets/bvagent.ps1'))
$block = [regex]::Match($source, '(?s)# >>> share quick access.*?# <<< share quick access')
if (-not $block.Success) { throw 'missing Quick Access implementation' }
. ([scriptblock]::Create($block.Value))
function Assert($ok, $why) { if (-not $ok) { throw "FAIL: $why" } }
$script:pins = 0
$script:logs = @()
$script:fail = $false
function Log($m) { $script:logs += $m }
function New-Object([string]$ComObject) {
    Assert ($ComObject -eq 'Shell.Application') 'Shell COM application'
    if ($script:fail) { throw 'no interactive Shell' }
    $item = [pscustomobject]@{}
    $item | Add-Member ScriptMethod InvokeVerb { param($verb)
        Assert ($verb -eq 'pintohome') 'pin verb'
        $script:pins++
    }
    $shell = [pscustomobject]@{ Item = $item }
    $shell | Add-Member ScriptMethod Open { param($path) $script:opened += $path }
    $shell | Add-Member ScriptMethod Namespace { param($path)
        Assert ([IO.Directory]::Exists($path)) 'folder exists before pin'
        $script:shellRoot = $path
        [pscustomobject]@{ Self = $this.Item }
    }
    return $shell
}
$old = $env:ProgramData
$oldLocal = $env:LOCALAPPDATA
$temp = Join-Path ([IO.Path]::GetTempPath()) ('bv-pin-' + [guid]::NewGuid().ToString('N'))
$env:ProgramData = Join-Path $temp 'ProgramData'
$env:LOCALAPPDATA = Join-Path $temp 'LocalAppData'
[void][IO.Directory]::CreateDirectory($temp)
try {
    $root = Join-Path $temp 'share'
    Pin-ShareQuickAccess $root
    Assert ($script:pins -eq 0 -and -not $script:BvSharePinAttempted) 'missing folder does nothing'
    [void][IO.Directory]::CreateDirectory($root)
    # LSR appends a separator; the marker and Shell must use the same path as a bare root.
    Pin-ShareQuickAccess ($root + [IO.Path]::DirectorySeparatorChar)
    $marker = Join-Path $env:LOCALAPPDATA 'BridgeVM/share-quick-access.attempted'
    Assert ([IO.File]::ReadAllText($marker) -ceq $root) 'trailing separator normalized in marker'
    Assert ($script:shellRoot -ceq $root) 'trailing separator normalized for Shell'
    Assert ($script:pins -eq 1 -and [IO.File]::Exists($marker)) 'pin and persistent marker'
    # The display-driver install moves an unlocked ProgramData\BridgeVM aside, marker and all.
    Assert (-not [IO.Directory]::Exists((Join-Path $env:ProgramData 'BridgeVM'))) 'marker kept out of ProgramData'
    Assert ($script:logs.Count -eq 1 -and $script:logs[0] -eq ('SHARE Quick Access pin attempted ' + $root)) 'one attempt log line'
    $script:BvSharePinAttempted = $false # a new agent process; user has unpinned
    Pin-ShareQuickAccess $root
    Assert ($script:pins -eq 1 -and $script:logs.Count -eq 1) 'restart respects manual unpin without another attempt log'
    [IO.File]::Delete($marker)
    $script:BvSharePinAttempted = $false
    $script:fail = $true
    $script:logs = @()
    Pin-ShareQuickAccess $root
    Assert ($script:logs.Count -eq 1 -and [IO.File]::Exists($marker)) 'failure silent except one log line'
    $script:BvSharePinAttempted = $false
    Pin-ShareQuickAccess $root
    Assert ($script:logs.Count -eq 1) 'failed attempt also never repeated'
    [IO.File]::Delete($marker)
    $script:BvSharePinAttempted = $false
    $script:fail = $false
    $olderMarker = Join-Path $env:ProgramData 'BridgeVM/share-quick-access.attempted'
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($olderMarker))
    [IO.File]::WriteAllText($olderMarker, $root)
    Pin-ShareQuickAccess $root
    Assert ($script:pins -eq 1 -and $script:logs.Count -eq 1) 'an older agent marker in ProgramData is respected'
    [IO.File]::Delete($olderMarker)
    $script:BvSharePinAttempted = $false
    Pin-ShareQuickAccess $root
    Assert ($script:pins -eq 1 -and [IO.File]::Exists($marker)) 'the older marker carries over, so moving ProgramData\BridgeVM aside later changes nothing'
    Assert ($source.Contains('Pin-ShareQuickAccess $rootFull')) 'called only from sharing LSR'
    $script:opened = @()
    $script:BvShareRoot = $null
    Assert ((Open-BvShare).Exit -eq 1) 'nothing listed yet'
    $script:BvShareRoot = Join-Path $temp 'My shared files & notes'
    Assert ((Open-BvShare).Exit -eq 1) 'missing folder is not created'
    [void][IO.Directory]::CreateDirectory($script:BvShareRoot)
    $expected = $script:BvShareRoot
    $script:BvShareRoot += [IO.Path]::DirectorySeparatorChar
    Assert ((Open-BvShare).Exit -eq 0) 'open the listed folder'
    Assert ($script:opened.Count -eq 1 -and $script:opened[0] -ceq $expected) 'one literal path, no arguments'
    $other = Join-Path $temp 'Another folder'
    [void][IO.Directory]::CreateDirectory($other)
    $script:BvCopyRoots = @{ '1' = $other + [IO.Path]::DirectorySeparatorChar }
    Assert ((Open-BvShare '2').Exit -eq 1) 'an unlisted copy cannot open the main folder'
    Assert ((Open-BvShare '1').Exit -eq 0 -and $script:opened[1] -ceq $other) 'open the numbered copy'
    Assert ((Open-BvShare).Exit -eq 0 -and $script:opened[2] -ceq $expected) 'the main folder remains selected'
    $script:fail = $true
    Assert ((Open-BvShare).Exit -eq 1) 'report a missing shell'
    'PASS: Quick Access and opening the shared folder'
} finally {
    $env:ProgramData = $old
    $env:LOCALAPPDATA = $oldLocal
    Remove-Item -LiteralPath $temp -Recurse -Force
}
