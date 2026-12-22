# DRAGOUT (bvagent.ps1 Invoke-BvDragOut): the dragged files go to the Mac in the list CLIPXF uses, folders
# before what is in them, and nothing when a listed item is gone. With Windows PowerShell both C# sources must
# compile as the agent compiles them (C# 5); the drag itself needs a desktop and is checked in a VM.
$ErrorActionPreference = 'Stop'
$tokens = $null; $errors = $null
$agentPath = Join-Path $PSScriptRoot '../../scripts/win-assets/bvagent.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile($agentPath, [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw 'resident agent parse failure' }
foreach ($name in 'Get-IoPath', 'Get-FilesPart') {
    $found = @($ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -ceq $name })
    if ($found.Count -ne 1) { throw "expected one $name, found $($found.Count)" }
    . ([scriptblock]::Create($found[0].Extent.Text))
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('bv-dragout-' + [Guid]::NewGuid().ToString('N'))
$separator = [IO.Path]::DirectorySeparatorChar
try {
    [void][IO.Directory]::CreateDirectory("$root${separator}Photos")
    [IO.File]::WriteAllText("$root${separator}Photos${separator}in.txt", 'abc')
    [IO.File]::WriteAllText("$root${separator}a.txt", 'hello')
    $part = Get-FilesPart @("$root${separator}Photos", "$root${separator}gone.txt", "$root${separator}a.txt") 4096
    $count, $list = $part.Split(' ')
    $lines = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($list)).TrimEnd("`n").Split("`n")
    $seen = ($lines | ForEach-Object { $f = $_.Split('|', 5); $f[0] + $f[1] + ' ' + $f[2] + ' ' + $f[4].Substring($root.Length + 1).Replace('\', '/') }) -join ', '
    if ($count -cne '3' -or $seen -cne '11 0 Photos, 00 3 Photos/in.txt, 01 5 a.txt') { throw "listed $count`: $seen" }
    if ((Get-FilesPart @("$root${separator}Photos", "$root${separator}a.txt") 2) -cne '3 -') { throw 'a list past the limit names its count only' }
    if ((Get-FilesPart @() 4096) -cne '0 -') { throw 'no files is 0' }
} finally { [IO.Directory]::Delete($root, $true) }

if ($PSVersionTable.PSEdition -eq 'Desktop') {
    foreach ($name in '$script:BvDragOutProgram', '$script:BvDragOutSource') {
        $source = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -ceq $name }, $true))[0]
        . ([scriptblock]::Create($source.Extent.Text))
    }
    Add-Type -TypeDefinition $script:BvDragOutSource
    $exe = Join-Path ([IO.Path]::GetTempPath()) ('bv-dragout-' + [Guid]::NewGuid().ToString('N') + '.exe')
    try {
        Add-Type -TypeDefinition $script:BvDragOutProgram -ReferencedAssemblies System.Windows.Forms, System.Drawing -OutputType WindowsApplication -OutputAssembly $exe
        if (-not [IO.File]::Exists($exe)) { throw 'the drag program was not built' }
    } finally { if ([IO.File]::Exists($exe)) { [IO.File]::Delete($exe) } }
}
'PASS: DRAGOUT lists dragged files as CLIPXF does'
