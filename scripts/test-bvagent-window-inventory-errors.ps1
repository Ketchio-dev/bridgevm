# The agent runs with ErrorActionPreference Continue: a failed inventory must still throw, with no rows sent.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'win-assets/bvagent-window-inventory.ps1')
function Assert-Fails([string]$Name, [scriptblock]$Action) {
    $ErrorActionPreference = 'Continue'
    $rows = New-Object 'System.Collections.Generic.List[string]'
    $failed = $false
    try { & $Action | ForEach-Object { $rows.Add($_) } } catch { $failed = $true }
    if (-not $failed -or $rows.Count -ne 0) { throw "$Name did not fail closed: $($rows -join '|')" }
}
$good = [pscustomobject]@{ Handle='42'; ProcessId=7; X=0; Y=0; Width=10; Height=10; Title='one' }
$bad = [pscustomobject]@{ Handle='43'; ProcessId=7; X=0; Y=0; Width=10; Height=10; Title=([string][char]0xd800) }
Assert-Fails 'invalid title' { ConvertTo-BvWindowInventoryLines -Rows @($good, $bad) }
function Get-BvWindowInventoryType { throw 'no provider' }
Assert-Fails 'missing provider' { Get-BvWindowInventoryLines }
Add-Type -TypeDefinition 'namespace BridgeVM { public static class FailingInventory { public static object[] Enumerate() { throw new System.InvalidOperationException("provider"); } } }'
function Get-BvWindowInventoryType { return [BridgeVM.FailingInventory] }
Assert-Fails 'failed provider' { Get-BvWindowInventoryLines }
Write-Output 'PASS: unguarded Continue cannot leak inventory rows or hide provider failures'
