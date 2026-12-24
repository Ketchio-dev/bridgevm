# CONTROLS (bvagent-window-inventory.ps1): the resident's own dispatch around a stand-in for the program, and the
# program's source as the guest compiles it (C# 5). Reading a real window needs a desktop and is checked in a VM.
$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot 'win-assets'
. (Join-Path $root 'bvagent-window-inventory.ps1')
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'bvagent.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'agent parse' }
$switches = $ast.FindAll({ param($n) $n -is [Management.Automation.Language.SwitchStatementAst] }, $true)
$clause = @($switches | ForEach-Object { $_.Clauses } | Where-Object { $_.Item1.Extent.Text -ceq "'CONTROLS'" })
if ($clause.Count -ne 1) { throw 'resident verb missing' }
$invoke = [scriptblock]::Create($clause[0].Item2.Extent.Text.Trim('{', '}'))
function Write-CommandResult($Handle, $Result) { $Result }
function Log($Text) { }
function Initialize-BvLauncher { }
function Get-BvProgram($Name, $Source, $References) { return 'program.exe' }
function Start-BvProgram([string]$Command, [int]$Milliseconds) {
    $script:path = $Command.Split('"')[3]
    $file = [IO.File]::Open($script:path, 'Open', 'ReadWrite', 'ReadWrite, Delete')
    try {
        $script:request = [IO.StreamReader]::new($file).ReadToEnd()
        if ($null -ne $script:answer) {
            $file.SetLength(0)
            $bytes = [Text.Encoding]::ASCII.GetBytes($script:answer)
            $file.Write($bytes, 0, $bytes.Length)
        }
    } finally { $file.Dispose() }
    return $script:failed
}
function Dispatch([string]$arg) { $h = 1; & $invoke }
$tag = '12345678-1234-1234-1234-123456789abc'
$list = "list 9223372036854775807 4294967295"
$press = 'press 42 7 button ' + ('7Iqk' * 256) + ' -'
$set = 'set 42 7 edit - - ' + ('7Iqk' * 4096)
foreach ($case in @(
    @($list, "a`nEND complete`n", $null, "a`nEND complete"),
    @($list, "a`nb`ntorn", 'timeout', "a`nb"),       # Whole lines written before the app stopped answering.
    @($list, $null, 'timeout', 'ERR timeout'),       # The request itself is never taken for an answer.
    @($list, '', $null, 'ERR empty'),
    @($press, "SENT invoke`n", 'timeout', 'SENT invoke'),
    @($set, "SENT value`nDONE`n", $null, "SENT value`nDONE"))) {
    $line, $script:answer, $script:failed, $expected = $case
    $result = Dispatch "$tag $line"
    if ($result.Exit -ne 0 -or $result.Out -cne $expected -or $script:request -cne $line) { throw "answer to ${line}: $($result.Out)" }
    if ([IO.File]::Exists($script:path)) { throw 'the request file was left behind' }
}
$script:request = $null
foreach ($bad in '', $list, "$tag list 0 7", "$tag list 42 7 `"x`"", "$tag press 42 7 button a`"b -", "$tag $list`n", "$tag close 42 7") {
    $result = Dispatch $bad
    if ($result.Exit -ne 1 -or $result.Out -cne 'ERR unavailable' -or $script:request) { throw "accepted: $bad" }
}
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    $base = Join-Path ([IO.Path]::GetTempPath()) ('bv-controls-' + [Guid]::NewGuid().ToString('N'))
    try {
        Add-Type -TypeDefinition $script:BvControlsProgram -OutputType WindowsApplication -OutputAssembly "$base.exe"
        [IO.File]::WriteAllText("$base.txt", 'list 1 1')
        Start-Process "$base.exe" "`"$base.txt`"" -Wait
        # No such window; a build runner is an administrator, which the program refuses first.
        $answer = [IO.File]::ReadAllText("$base.txt")
        if ($answer -cnotmatch '\AERR (elevated|desktop|window)\n\z') { throw "program: $answer" }
    } finally { Remove-Item "$base.*" }
} else { Add-Type -TypeDefinition $script:BvControlsProgram -CompilerOptions '-langversion:5' }
'PASS: CONTROLS request, whole answers, timeout and cleanup'
