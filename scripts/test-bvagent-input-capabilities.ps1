$ErrorActionPreference = 'Stop'
$agent = Join-Path $PSScriptRoot 'win-assets/bvagent.ps1'
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($agent, [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw 'capability agent parse failure' }
$definition = $ast.Find({ param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Get-InputCapabilities'
}, $true)
if ($null -eq $definition) { throw 'missing resident capability function' }
. ([scriptblock]::Create($definition.Extent.Text))
. (Join-Path $PSScriptRoot 'win-assets/bvagent-input.ps1')
$id = '12345678-1234-1234-1234-123456789abc'
$result = Get-InputCapabilities $id
# The drag marker comes last (test-bvagent-pointer-drag.ps1).
$drag = "`nBVINPUT_POINTER $id DRAG"
if (-not $result.Out.EndsWith($drag)) { throw 'drag support not advertised' }
$result.Out = $result.Out.Substring(0, $result.Out.Length - $drag.Length)
# A process that already loaded the older input assembly keeps its valid
# keyset and omits the optional text helper until the agent restarts.
$queued = if ('BridgeVM.BvTextPackets' -as [type]) { "`nBVINPUT_TEXT $id QUEUED_DISPATCH" } else { '' }
if ($result.Exit -ne 0 -or $result.Out -cne ('BVINPUT_CAPS ' + $id + ' 3 TEXTINPUT KEYINPUT POINTERINPUT 65536' + "`nBVINPUT_KEYS $id SHIFT_ENTER_SPACE`nBVINPUT_CHORDS $id CTRL_SHIFT_CHORDS`nBVINPUT_CHORDS $id MODIFIER_CHORDS`nBVINPUT_KEYS $id PRINTSCREEN`nBVINPUT_KEYS $id HOLD`nBVINPUT_POINTER $id SCROLL_UNITS`nBVINPUT_POINTER $id MODIFIERS`nBVINPUT_POINTER $id MIDDLE`nBVINPUT_POINTER $id XBUTTONS`nBVINPUT_POINTER $id DOUBLECLICK" + $queued)) {
    throw 'resident capability response mismatch'
}
foreach ($invalid in @('', 'invalid', ($id + ' extra'), ($id + "`n"), ($id + "`r`n"))) {
    if ((Get-InputCapabilities $invalid).Exit -eq 0) { throw 'invalid capability UUID accepted' }
}
if (-not $ast.Extent.Text.Contains("'INPUTCAPS' { Write-CommandResult `$h (Get-InputCapabilities `$arg) }")) {
    throw 'capability wire dispatch missing'
}
function Invoke-UnicodeInput { return @{ Exit = 1; Out = 'BVINPUT_FAILED unavailable' } }
if ((Get-InputCapabilities $id).Exit -eq 0) { throw 'unavailable input module advertised' }
& (Join-Path $PSScriptRoot 'test-bvagent-key-capabilities.ps1')
