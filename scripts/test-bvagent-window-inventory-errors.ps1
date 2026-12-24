$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ('BridgeVM inventory errors ' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $root | Out-Null
$module = Join-Path $root 'bvagent-window-inventory.ps1'
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'win-assets/bvagent-window-inventory.ps1') -Destination $module
$prefix = '$ErrorActionPreference = ''Continue''' + "`n. '" + $module.Replace("'", "''") + "'`n"
$cases = @{
    invalid_utf8 = @'
$row = [pscustomobject]@{Handle='42';ProcessId=7;X=0;Y=0;Width=10;Height=10;Title=([string][char]0xd800)}
ConvertTo-BvWindowInventoryLines -Rows @($row)
'@
    native_failure = @'
$assembly = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly(
    [Reflection.AssemblyName]::new('BridgeVM.InventoryFailureFixture'), [Reflection.Emit.AssemblyBuilderAccess]::Run)
$type = $assembly.DefineDynamicModule('main').DefineType('BridgeVM.NativeWindowInventory',
    [Reflection.TypeAttributes]'Public, Abstract, Sealed')
$method = $type.DefineMethod('Enumerate', [Reflection.MethodAttributes]'Public, Static', [object[]], [Type[]]@())
$il = $method.GetILGenerator()
# Keep the exception marker one word: redirected pwsh may wrap a sentence with ANSI line prefixes.
$il.Emit([Reflection.Emit.OpCodes]::Ldstr, 'BvFixtureProviderFailure')
$il.Emit([Reflection.Emit.OpCodes]::Newobj, [InvalidOperationException].GetConstructor([Type[]]@([string])))
$il.Emit([Reflection.Emit.OpCodes]::Throw)
$null = $type.CreateType()
Get-BvWindowInventoryLines
'@
    missing_provider = 'Get-BvWindowInventoryLines'
}
try {
    foreach ($name in $cases.Keys) {
        $script = Join-Path $root ($name + '.ps1')
        [IO.File]::WriteAllText($script, $prefix + $cases[$name] + "`nWrite-Output 'UNREACHED'`n", [Text.Encoding]::UTF8)
        $stdout = Join-Path $root 'stdout.txt'; $stderr = Join-Path $root 'stderr.txt'
        $child = Start-Process (Get-Process -Id $PID).Path -PassThru -Wait -RedirectStandardOutput $stdout -RedirectStandardError $stderr `
            -ArgumentList @('-NoLogo', '-NoProfile', '-File', ('"' + $script + '"'))
        $errorText = [IO.File]::ReadAllText($stderr)
        if ($child.ExitCode -eq 0 -or (Get-Item $stdout).Length -ne 0 -or !$errorText) { throw "$name did not fail closed under unguarded Continue" }
        if ($name -eq 'native_failure' -and $errorText -cnotmatch 'BvFixtureProviderFailure') { throw 'Native failure fixture did not reach the emitted provider' }
    }
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
Write-Output 'PASS: unguarded Continue cannot leak inventory rows or hide provider failures'
