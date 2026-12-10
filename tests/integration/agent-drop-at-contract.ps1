# DROPAT (bvagent.ps1 Invoke-BvDropAt): after a Finder drop has copied its items to the Desktop, they
# are dropped on the window at the Mac drop's point. The agent takes two coordinates up to 16384 and
# one or more names that Test-DropName takes, directly below Get-DropRoot, that exist and are no
# reparse points; the native drop gets the full paths in order. Anything else is refused before the
# drop. The native answer maps to 'OK DROPAT <copy|move|link|none|desktop>', and a failure to
# 'ERR DROPAT failed'. With Windows PowerShell the helper must compile as the agent compiles it (C# 5).
# Get-DropRoot is a temporary folder and the native drop is a stub.
$ErrorActionPreference = 'Stop'
$tokens = $null; $errors = $null
$agentPath = Join-Path $PSScriptRoot '../../scripts/win-assets/bvagent.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile($agentPath, [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw 'resident agent parse failure' }
$names = @('Get-IoPath', 'Test-DropName', 'Invoke-BvDropAt')
$section = @($ast.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -in $names
})
if ($section.Count -ne $names.Count) { throw "expected $($names -join ', '), found $($section.Count)" }
foreach ($statement in $section) { . ([scriptblock]::Create($statement.Extent.Text)) }

$script:logged = New-Object 'System.Collections.Generic.List[string]'
function Log([string]$Message) { [void]$script:logged.Add($Message) }
function B64([string]$Text) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text)) }
$script:calls = New-Object 'System.Collections.Generic.List[object]'
$script:answer = 'move'
$stub = {
    param($X, $Y, $Items)
    [void]$script:calls.Add([pscustomobject]@{ X = $X; Y = $Y; Items = @($Items) })
    if ($script:answer -ceq 'throw') { throw 'native detail' }
    return $script:answer
}
$windows = $IsWindows -or $PSVersionTable.PSEdition -eq 'Desktop'

$root = Join-Path ([IO.Path]::GetTempPath()) ('bv-dropat-' + [Guid]::NewGuid().ToString('N'))
$outside = Join-Path ([IO.Path]::GetTempPath()) ('bv-dropat-outside-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
[void][IO.Directory]::CreateDirectory($outside)
function Get-DropRoot { return $root }
$cases = 0
try {
    # 1. What a drop left on the Desktop is dropped at the point: the full paths, in the order given.
    $hangul = [string][char]0xBCF4 + [char]0xACE0 + [char]0xC11C
    $dropped = @('notes.txt', "$hangul 2026.docx", 'a, b.txt', 'Photos')
    foreach ($name in $dropped) {
        if ($name -ceq 'Photos') { [void][IO.Directory]::CreateDirectory((Join-Path $root $name)) }
        else { [IO.File]::WriteAllText((Join-Path $root $name), 'x') }
    }
    $reply = Invoke-BvDropAt ('640 400 ' + (($dropped | ForEach-Object { B64 $_ }) -join ' ')) $stub
    if ($reply -cne 'OK DROPAT move' -or $script:calls.Count -ne 1) { throw "not dropped: $reply" }
    $call = $script:calls[0]
    if ($call.X -ne 640 -or $call.Y -ne 400) { throw "point changed: $($call.X),$($call.Y)" }
    $expected = @($dropped | ForEach-Object { [IO.Path]::Combine($root, $_) })
    if (($call.Items -join '|') -cne ($expected -join '|')) { throw "items changed: $($call.Items -join '|')" }
    $cases++

    # 2. The native answer: the five words pass, anything else is none, a failure is an error.
    foreach ($word in @('copy', 'move', 'link', 'none', 'desktop', 'Move', 'timeout', '', 'copy now')) {
        $script:answer = $word
        $want = if ($word -cmatch '^(copy|move|link|none|desktop)\z') { 'OK DROPAT ' + $word } else { 'OK DROPAT none' }
        $reply = Invoke-BvDropAt ('0 0 ' + (B64 'notes.txt')) $stub
        if ($reply -cne $want) { throw "answer [$word] became $reply" }
        $cases++
    }
    $script:answer = 'throw'
    $reply = Invoke-BvDropAt ('16384 16384 ' + (B64 'notes.txt')) $stub
    if ($reply -cne 'ERR DROPAT failed') { throw "a failed drop: $reply" }
    $cases++
    $script:answer = 'move'

    # 3. Nothing is dropped for a request that is not two coordinates and dropped names.
    $script:calls.Clear()
    [IO.File]::WriteAllText((Join-Path $outside 'secret.txt'), 'x')
    $ok = B64 'notes.txt'
    $refused = @('', '640 400', "640 400 ", "-1 400 $ok", "640 -1 $ok", "16385 0 $ok", "0 16385 $ok", "123456 0 $ok",
        "x 0 $ok", "0.5 0 $ok", "640  400 $ok", "640 400 $ok ", "640 400 not-base64!", "640 400 $ok $((B64 '..'))",
        "0 0 $((B64 '..\secret.txt'))", "0 0 $((B64 (Join-Path $outside 'secret.txt')))", "0 0 $((B64 'C:\Windows\notepad.exe'))",
        "0 0 $((B64 'a/b'))", "0 0 $((B64 'CON'))", "0 0 $((B64 'trailing.'))", "0 0 $((B64 ('x' + [char]0 + 'y')))",
        ("0 0 " + (@($ok) * 1025 -join ' ')))
    foreach ($arg in $refused) {
        $reply = Invoke-BvDropAt $arg $stub
        if ($reply -cne 'ERR DROPAT refused') { throw "not refused: [$($arg.Substring(0, [Math]::Min(60, $arg.Length)))] $reply" }
        $cases++
    }
    if ($script:calls.Count -ne 0) { throw 'a refused request reached the drop' }

    # 4. A name that is no longer on the Desktop (moved or deleted since) is missing, and so is a link.
    $reply = Invoke-BvDropAt ("0 0 $ok " + (B64 'secret.txt')) $stub
    if ($reply -cne 'ERR DROPAT missing' -or $script:calls.Count -ne 0) { throw "an absent item: $reply" }
    $cases++
    $link = Join-Path $root 'link'
    $linked = $false
    try {
        if ($windows) { [void](New-Item -ItemType Junction -Path $link -Target $outside) }
        else { [void](New-Item -ItemType SymbolicLink -Path $link -Target $outside) }
        $linked = $true
    } catch { Write-Host "no link on this system: $($_.Exception.Message)" }
    if ($linked) {
        $reply = Invoke-BvDropAt ('0 0 ' + (B64 'link')) $stub
        if ($reply -cne 'ERR DROPAT missing' -or $script:calls.Count -ne 0) { throw "a link: $reply" }
        $cases++
    }

    # 5. The resident dispatch answers DROPAT on its own line.
    $text = [IO.File]::ReadAllText($agentPath)
    if (-not $text.Contains("'DROPAT' { Write-Line `$h (Invoke-BvDropAt `$arg) 'DROPAT' }")) { throw 'DROPAT is not dispatched' }
    $cases++

    # 6. The native drop compiles as the agent, which runs in Windows PowerShell 5.1, compiles it. (PowerShell 7
    # would need .NET's separate WinForms reference assemblies, and no agent runs there.)
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        $assign = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and
            $n.Left.Extent.Text -ceq '$script:BvDropAtSource' }, $true))
        if ($assign.Count -ne 1) { throw 'BvDropAtSource not found' }
        $source = $assign[0].Right.Expression.Value
        Add-Type -TypeDefinition $source -ReferencedAssemblies System.Windows.Forms, System.Drawing -ErrorAction Stop
        $drop = [BridgeVM.BvDropAt].GetMethod('Drop')
        if ($null -eq $drop -or $drop.ReturnType -ne [string] -or $drop.GetParameters().Count -ne 3) { throw 'Drop(x, y, paths) changed' }
        $cases++
    }
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $outside -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "DROPAT contract: $cases cases passed"
