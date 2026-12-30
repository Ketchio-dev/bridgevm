$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot 'win-assets'
. (Join-Path $root 'bvagent-input.ps1')
$id = '01234567-89AB-CDEF-0123-456789ABCDEF'
$text = [string][char]0xD55C + [char]::ConvertFromUtf32(0x1F642)
$payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text))
$script:seen = $null
$sender = { param($value) $script:seen = $value; return [uint32]($value.Length * 2) }
$result = Invoke-UnicodeInput "$id $payload" $sender
if ($result.Exit -ne 0 -or $result.Out -cne "BVINPUT_INSERTED $id 6" -or $script:seen -cne $text) {
    throw 'valid Unicode request did not preserve text and receipt identity'
}
$typed = [BridgeVM.BvUnicodeInput]::Build("`r`n") | ForEach-Object { '{0:x}/{1}' -f $_.Data.Keyboard.VirtualKey, $_.Data.Keyboard.Flags }
if ("$typed" -cne 'd/0 d/2 d/0 d/2') { throw 'a line break is not the Enter key' }
foreach ($bad in @("invalid $payload", "$id ", "$id !", "$id YQ== extra", "$id /w==", "$id YQ==`n", "$id`n YQ==", "$id YQ==`r`n", "$id`r`n YQ==")) {
    $script:seen = $null
    $result = Invoke-UnicodeInput $bad $sender
    if ($result.Exit -eq 0 -or $null -ne $script:seen) { throw 'invalid input reached sender' }
}
$result = Invoke-UnicodeInput "$id $payload" { param($value) return [uint32]1 }
if ($result.Exit -eq 0 -or $result.Out -notlike "BVINPUT_FAILED $id *") { throw 'partial insertion accepted' }
$result = Invoke-UnicodeInput "$id $payload" { throw 'sender unavailable' }
if ($result.Exit -eq 0 -or $result.Out -notlike "BVINPUT_FAILED $id *") { throw 'sender failure escaped receipt' }
$oversized = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(('a' * 65537)))
$script:seen = $null
$result = Invoke-UnicodeInput "$id $oversized" $sender
if ($result.Exit -eq 0 -or $null -ne $script:seen) { throw 'oversized request reached sender' }
# A generic fake sender cannot prove editor dispatch. S mode must report a
# positive no-dispatch result without invoking it, so a host can fall back.
$script:seen = $null
$result = Invoke-UnicodeInput "$id $payload S" $sender
if ($result.Exit -ne 0 -or $result.Out -cne "BVTEXT_UNSUPPORTED $id" -or $null -ne $script:seen) { throw 'queued text did not preserve the unsupported boundary' }
$result = Invoke-UnicodeInput "$id $payload A" $sender
if ($result.Exit -ne 0 -or $result.Out -cne "BVINPUT_INSERTED $id 6" -or $script:seen -cne $text) {
    throw 'automatic text fallback did not preserve the insertion receipt'
}
foreach ($bad in @("$id $payload s", "$id $payload S extra")) {
    $result = Invoke-UnicodeInput $bad $sender
    if ($result.Exit -eq 0) { throw 'invalid queued extension accepted' }
}
$result = Invoke-UnicodeInput "$id $payload S" $sender $true
if ($result.Exit -eq 0) { throw 'queued text extension accepted on KEYINPUT' }
Write-Output 'Queued text framing and no-dispatch fallback: PASS'

Write-Output 'Unicode encoding and resident request contracts: PASS (no native input injected)'
& (Join-Path $PSScriptRoot 'test-bvagent-input-assets.ps1')
& (Join-Path $PSScriptRoot 'test-bvagent-key-input.ps1')

& (Join-Path $PSScriptRoot 'test-bvagent-input-capabilities.ps1')
