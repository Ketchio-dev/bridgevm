# Contract for the guest agent's clipboard image, HTML and file verbs (CLIPCAPS, CLIPX,
# CLIPSETIMG, CLIPXH, CLIPSETH, CLIPXF, CLIPSETFILES) and the CLIPCAPS PUSH change watcher
# (BridgeVM.BvClipWatch).
# PowerShell 7: compiles BridgeVM.BvClipImage as C# 5 (/langversion:5) against an
# in-memory Windows Forms stand-in and drives the three verbs through it.
# Windows PowerShell 5.1 (Windows): the agent's own Add-Type compile and the real
# clipboard, read back through Windows Forms in this STA session.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$agentPath = Join-Path $root 'scripts/win-assets/bvagent.ps1'
$source = [IO.File]::ReadAllText($agentPath)
$tokens = $null; $errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($agentPath, [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw "bvagent.ps1 does not parse: $($errors[0])" }

$block = [regex]::Match($source, '(?s)# >>> clipboard images.*?# <<< clipboard images')
if (-not $block.Success) { throw 'clipboard image block not found' }
$watchBlock = [regex]::Match($source, '(?s)# >>> clipboard watch.*?# <<< clipboard watch')
if (-not $watchBlock.Success) { throw 'clipboard watch block not found' }
$cases = @{}
foreach ($verb in @('CLIPX', 'CLIPCAPS', 'CLIPSETIMG', 'CLIPXH', 'CLIPSETH', 'CLIPXF', 'CLIPSETFILES')) {
    $found = [regex]::Matches($source, "(?s)\n                '$verb' \{(?<body>.*?)\r?\n                \}\r?\n")
    if ($found.Count -ne 1) { throw "expected exactly one $verb implementation" }
    $cases[$verb] = [scriptblock]::Create($found[0].Groups['body'].Value)
}
. ([scriptblock]::Create($block.Value))
$ioPath = [regex]::Match($source, "(?s)\nfunction Get-IoPath\b.*?\r?\n\}\r?\n")
if (-not $ioPath.Success) { throw 'Get-IoPath not found' }
. ([scriptblock]::Create($ioPath.Value))
. ([scriptblock]::Create($watchBlock.Value))
$script:BvClipDir = Join-Path ([IO.Path]::GetTempPath()) ('bv-clip-test-' + [Guid]::NewGuid().ToString('N'))
$script:logged = New-Object System.Collections.Generic.List[string]
function Log([string]$m) { $script:logged.Add($m) }
function Write-Line($handle, [string]$line, [string]$label) { $line }
function Get-Clipboard { param([switch]$Raw) $script:fakeText }
$h = [IntPtr]::Zero
$script:BvClipSeq = [uint32]4294967295
$script:BvClipCache = ''
$desktop = $PSVersionTable.PSEdition -ne 'Core'

function Assert($condition, [string]$what) { if (-not $condition) { throw "FAIL: $what" } }
function B64([string]$text) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text)) }
function Run([string]$verb, [string]$argument) { $arg = $argument; return ,@(& $cases[$verb]) }

if ($desktop) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $K = Add-Type -MemberDefinition '[DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();' -Name 'BvClipTestUser32' -Namespace 'BridgeVM' -PassThru
    Assert (Initialize-ClipImage) 'the agent compiles its clipboard image helper'
    # The poll verbs then read the text through BvClipText.Get on the real clipboard.
    Assert (Initialize-ClipText) 'the agent compiles its clipboard text helper'
    function New-Png([int]$width, [int]$height) {
        $bitmap = New-Object System.Drawing.Bitmap $width, $height
        for ($x = 0; $x -lt $width; $x++) { for ($y = 0; $y -lt $height; $y++) { $bitmap.SetPixel($x, $y, [Drawing.Color]::FromArgb(255, (40 * $x) % 256, (60 * $y) % 256, 128)) } }
        $stream = New-Object IO.MemoryStream
        $bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
        $bitmap.Dispose()
        return ,$stream.ToArray()
    }
    function Copy-Bitmap([int]$width, [int]$height) { [Windows.Forms.Clipboard]::SetImage((New-Object Drawing.Bitmap $width, $height)) }
    function Copy-Text([string]$text) { [Windows.Forms.Clipboard]::SetText($text); $script:fakeText = $text }
    function Copy-Cells([string]$text) {
        $data = New-Object Windows.Forms.DataObject
        $data.SetData('Biff12', $false, (New-Object IO.MemoryStream (,[byte[]](1, 2, 3))))
        $data.SetData([Windows.Forms.DataFormats]::UnicodeText, $true, $text)
        $data.SetData([Windows.Forms.DataFormats]::Bitmap, $true, (New-Object Drawing.Bitmap 4, 5))
        [Windows.Forms.Clipboard]::SetDataObject($data, $true)
        $script:fakeText = $text
    }
    function Copy-Files([string[]]$paths) {
        $list = New-Object System.Collections.Specialized.StringCollection
        $list.AddRange($paths)
        [Windows.Forms.Clipboard]::SetFileDropList($list)
        $script:fakeText = $null
    }
} else {
    # The stand-in Get-Clipboard (top) serves the text: BvClipText would read the real one.
    $script:BvClipTextReady = $false
    # C# 5 is what Windows PowerShell 5.1 compiles; prove the option bites first.
    $rejected = $false
    try { Add-Type -TypeDefinition 'public static class BvLangCheck { public static string N() { return nameof(N); } }' -CompilerOptions '/langversion:5' -ErrorAction Stop } catch { $rejected = $true }
    Assert $rejected '/langversion:5 rejects nameof'
    $helper = [regex]::Match($script:BvClipImageSource, '(?s)^(?<usings>(using [^\n]*\n)+)(?<rest>.*)$')
    $stub = @'
namespace System.Windows.Forms {
    public interface IDataObject { bool GetDataPresent(string format, bool autoConvert); object GetData(string format, bool autoConvert); }
    public static class DataFormats { public const string UnicodeText = "UnicodeText"; public const string Bitmap = "Bitmap"; public const string FileDrop = "FileDrop"; }
    public class DataObject : IDataObject {
        readonly System.Collections.Generic.Dictionary<string, object> items = new System.Collections.Generic.Dictionary<string, object>();
        public void SetData(string format, bool autoConvert, object data) { items[format] = data; }
        public bool GetDataPresent(string format, bool autoConvert) { return items.ContainsKey(format); }
        public object GetData(string format, bool autoConvert) { object found; return items.TryGetValue(format, out found) ? found : null; }
    }
    public static class Application { public static int Exits; public static void ExitThread() { Exits++; } }
    public static class Clipboard {
        public static IDataObject Current;
        public static int Reads;
        // Reads left that fail as when another app holds the clipboard.
        public static int Busy;
        public static void SetDataObject(object data, bool copy, int retryTimes, int retryDelay) { Current = (IDataObject)data; BvTestSeq.Seq++; }
        public static IDataObject GetDataObject() {
            Reads++;
            if (Busy > 0) { Busy--; throw new System.Runtime.InteropServices.ExternalException("Requested Clipboard operation did not succeed."); }
            return Current;
        }
        public static bool ContainsFileDropList() { return Current != null && Current.GetDataPresent("FileDrop", true); }
        public static System.Collections.Specialized.StringCollection GetFileDropList() {
            System.Collections.Specialized.StringCollection list = new System.Collections.Specialized.StringCollection();
            if (ContainsFileDropList()) { list.AddRange((string[])Current.GetData("FileDrop", true)); }
            return list;
        }
    }
}
namespace System.Drawing.Imaging { public sealed class ImageFormat { public static readonly ImageFormat Png = new ImageFormat(); } }
namespace System.Drawing {
    public abstract class Image : System.IDisposable {
        public int Width; public int Height; public byte[] Bytes;
        public void Save(System.IO.Stream stream, System.Drawing.Imaging.ImageFormat format) { stream.Write(Bytes, 0, Bytes.Length); }
        public void Dispose() { }
    }
    public sealed class Bitmap : Image {
        public Bitmap(System.IO.Stream stream) {
            System.IO.MemoryStream copy = new System.IO.MemoryStream(); stream.CopyTo(copy); Bytes = copy.ToArray();
            if (!BridgeVM.BvClipImage.PngSize(Bytes, out Width, out Height)) { throw new System.ArgumentException("Parameter is not valid."); }
        }
        public Bitmap(int width, int height, byte[] encoded) { Width = width; Height = height; Bytes = encoded; }
    }
}
public static class BvTestSeq { public static uint Seq = 1; public static uint GetClipboardSequenceNumber() { return Seq; } }
'@
    Add-Type -TypeDefinition ($helper.Groups['usings'].Value + $helper.Groups['rest'].Value + "`n" + $stub) -CompilerOptions '/langversion:5' -ErrorAction Stop
    [void][IO.Directory]::CreateDirectory($script:BvClipDir)
    $script:BvClipImageReady = $true
    # Resolve the stand-ins from their own assembly: PowerShell 7 also ships System.Drawing.
    $asm = [BridgeVM.BvClipImage].Assembly
    $K = $asm.GetType('BvTestSeq')
    $TClipboard = $asm.GetType('System.Windows.Forms.Clipboard')
    $TDataObject = $asm.GetType('System.Windows.Forms.DataObject')
    $TBitmap = $asm.GetType('System.Drawing.Bitmap')
    function New-Png([int]$width, [int]$height) {
        $png = [byte[]](137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82) + [BitConverter]::GetBytes([Net.IPAddress]::HostToNetworkOrder($width)) + [BitConverter]::GetBytes([Net.IPAddress]::HostToNetworkOrder($height)) + [byte[]](8, 6, 0, 0, 0, 1, 2, 3, 4)
        return ,([byte[]]($png + (New-Object byte[] (7 * $width))))
    }
    function Set-Fake([object]$data) { $TClipboard::SetDataObject($data, $true, 1, 1) }
    function Copy-Bitmap([int]$width, [int]$height) {
        $data = $TDataObject::new()
        $data.SetData('Bitmap', $true, $TBitmap::new($width, $height, [byte[]](New-Png $width $height)))
        Set-Fake $data
    }
    function Copy-Text([string]$text) { $data = $TDataObject::new(); $data.SetData('UnicodeText', $true, $text); Set-Fake $data; $script:fakeText = $text }
    function Copy-Cells([string]$text) {
        $data = $TDataObject::new()
        $data.SetData('Biff12', $false, (New-Object IO.MemoryStream (,[byte[]](1, 2, 3))))
        $data.SetData('UnicodeText', $true, $text)
        $data.SetData('Bitmap', $true, $TBitmap::new(4, 5, [byte[]](New-Png 4 5)))
        Set-Fake $data; $script:fakeText = $text
    }
    function Copy-Files([string[]]$paths) { $data = $TDataObject::new(); $data.SetData('FileDrop', $true, [string[]]$paths); Set-Fake $data; $script:fakeText = $null }
    function Read-ClipHtml {
        $data = $TClipboard::Current
        if ($null -eq $data -or -not $data.GetDataPresent('HTML Format', $false)) { return @{ Bytes = $null; Size = 0 } }
        $bytes = $data.GetData('HTML Format', $false).ToArray()
        $end = [Array]::IndexOf($bytes, [byte]0)
        if ($end -ge 0) { $bytes = [byte[]]$bytes[0..($end - 1)] }
        return @{ Bytes = $bytes; Size = $bytes.Length }
    }
}

try {
    $caps = Run 'CLIPCAPS' ''
    Assert ($caps.Count -eq 1 -and $caps[0] -ceq ('CLIPCAPS IMAGE_PNG ' + (B64 $script:BvClipDir) + ' CF_HTML CF_HDROP CLIPSETFILES')) "CLIPCAPS marker: $caps"

    # Mac to Windows: the PUT file becomes text and image in one clipboard write.
    $png = New-Png 3 2
    $hostPath = $script:BvClipDir + '\host.png'
    $guestPath = $script:BvClipDir + '\guest.png'
    [IO.File]::WriteAllBytes($hostPath, $png)
    $reply = Run 'CLIPSETIMG' ((B64 $hostPath) + ' ' + (B64 'caption'))
    Assert ($reply.Count -eq 1 -and $reply[0] -ceq 'OK CLIPSETIMG 3 2') "CLIPSETIMG reply: $reply"
    Assert (-not (Test-Path -LiteralPath $hostPath)) 'host.png is consumed'
    Assert ([Convert]::ToBase64String([IO.File]::ReadAllBytes($guestPath)) -ceq [Convert]::ToBase64String($png)) 'the pushed PNG becomes guest.png'
    $sha = [BridgeVM.BvClipImage]::Sha256Hex($png)
    if ($desktop) {
        $image = [Windows.Forms.Clipboard]::GetImage()
        Assert ($image.Width -eq 3 -and $image.Height -eq 2 -and $image.GetPixel(2, 1).ToArgb() -eq [Drawing.Color]::FromArgb(255, 80, 60, 128).ToArgb()) 'GetImage shows the pushed pixels'
        Assert ([Windows.Forms.Clipboard]::GetText() -ceq 'caption') 'the copy keeps its text'
        $script:fakeText = 'caption'
    } else {
        $current = $TClipboard::Current
        Assert ($current.GetData('UnicodeText', $true) -ceq 'caption' -and $null -ne $current.GetData('Bitmap', $true)) 'text and bitmap formats'
        Assert ([Convert]::ToBase64String($current.GetData('PNG', $false).ToArray()) -ceq [Convert]::ToBase64String($png)) 'the PNG format holds the exact bytes'
    }
    $reads = if ($desktop) { 0 } else { $TClipboard::Reads }
    $poll = Run 'CLIPX' ''
    Assert ($poll[0] -ceq ('CLIPX 3 2 {0} {1} {2} {3}' -f $png.Length, $sha, (B64 $guestPath), (B64 'caption'))) "CLIPX after CLIPSETIMG: $poll"
    if (-not $desktop) { Assert ($TClipboard::Reads -eq $reads) 'served without reopening the clipboard' }

    # Windows to Mac: a bitmap-only copy is encoded as PNG into guest.png.
    Copy-Bitmap 4 5
    $script:fakeText = ''
    $poll = (Run 'CLIPX' '')[0].Split(' ')
    $bytes = [IO.File]::ReadAllBytes($guestPath)
    Assert ($poll[1] -eq '4' -and $poll[2] -eq '5' -and $poll[3] -eq [string]$bytes.Length -and $poll[4] -ceq [BridgeVM.BvClipImage]::Sha256Hex($bytes) -and $poll[5] -ceq (B64 $guestPath)) "CLIPX for a bitmap copy: $poll"
    $width = 0; $height = 0
    Assert ([BridgeVM.BvClipImage]::PngSize($bytes, [ref]$width, [ref]$height) -and $width -eq 4 -and $height -eq 5) 'guest.png is a 4x5 PNG'

    # A read that fails while another app holds the clipboard is tried again at the next poll,
    # three times at most for one copy.
    if (-not $desktop) {
        Copy-Bitmap 6 7
        $TClipboard::Busy = 1
        Assert ((Run 'CLIPX' '')[0] -clike 'CLIPX 0 0 0 - - *') 'a busy clipboard reads as no image'
        Assert ((Run 'CLIPX' '')[0] -clike 'CLIPX 6 7 *') 'the next poll reads the image'
        Copy-Bitmap 6 8
        $TClipboard::Busy = 3
        foreach ($i in 1..3) { [void](Run 'CLIPX' '') }
        Assert ((Run 'CLIPX' '')[0] -clike 'CLIPX 0 0 0 - - *') 'after three failed reads the copy stays as read'
    }

    # Over the side limit nothing is encoded; without an image the part is empty.
    Copy-Bitmap 16385 2
    Assert ((Run 'CLIPX' '')[0] -clike 'CLIPX 16385 2 0 - - *') 'an image over the limit is described, not encoded'
    Assert (-not (Test-Path -LiteralPath $guestPath)) 'and the previous file is gone'
    Copy-Text 'plain'
    Assert ((Run 'CLIPX' '')[0] -ceq ('CLIPX 0 0 0 - - ' + (B64 'plain'))) 'a text copy has no image part'
    # Copied Excel cells come with a picture of them: they go as their text, not the picture.
    Copy-Cells "a`tb"
    Assert ((Run 'CLIPX' '')[0] -ceq ('CLIPX 0 0 0 - - ' + (B64 "a`tb"))) 'copied cells have no image part'

    # A file that is no PNG is refused and changes nothing.
    [IO.File]::WriteAllBytes($hostPath, [Text.Encoding]::ASCII.GetBytes('MZ, not a PNG at all, but longer than an IHDR'))
    $before = @($script:BvClipSeq, $script:BvClipCache, $script:BvClipImgDesc)
    $reply = Run 'CLIPSETIMG' ((B64 $hostPath) + ' -')
    Assert ($reply.Count -eq 1 -and $reply[0] -clike 'ERR CLIPSETIMG *') "refusal: $reply"
    Assert ((@($script:BvClipSeq, $script:BvClipCache, $script:BvClipImgDesc) -join '|') -ceq ($before -join '|')) 'a refusal keeps the caches'

    # HTML: CLIPSETH writes the text and the exact "HTML Format" bytes in one clipboard
    # write; CLIPXH serves them as sent, and reads them back unchanged after a change.
    $u8 = [Text.Encoding]::UTF8
    $fragment = '<b>' + [char]0xAD75 + [char]0xAC8C + '</b> and <i>' + [char]0xD55C + [char]0xAE00 + '</i> ' + [char]0xD83D + [char]0xDE42
    $doc = "<html><body>`r`n<!--StartFragment-->" + $fragment + "<!--EndFragment-->`r`n</body>`r`n</html>"
    $sf = 105 + $u8.GetByteCount("<html><body>`r`n<!--StartFragment-->")
    $cf = $u8.GetBytes(("Version:0.9`r`nStartHTML:{0:D10}`r`nEndHTML:{1:D10}`r`nStartFragment:{2:D10}`r`nEndFragment:{3:D10}`r`n" -f 105, (105 + $u8.GetByteCount($doc)), $sf, ($sf + $u8.GetByteCount($fragment))) + $doc)
    $htmlText = [char]0xAD75 + [char]0xAC8C + ' and ' + [char]0xD55C + [char]0xAE00 + "`r`nline 2"
    $cfB64 = [Convert]::ToBase64String($cf)
    $reply = Run 'CLIPSETH' ((B64 $htmlText) + ' ' + $cfB64)
    Assert ($reply.Count -eq 1 -and $reply[0] -ceq 'OK CLIPSETH') "CLIPSETH reply: $reply"
    $wantXh = 'CLIPXH 0 0 0 - - {0} {1} {2}' -f $cf.Length, $cfB64, (B64 $htmlText)
    $reads = if ($desktop) { 0 } else { $TClipboard::Reads }
    Assert ((Run 'CLIPXH' '')[0] -ceq $wantXh) 'CLIPXH serves the pushed HTML and text'
    if (-not $desktop) { Assert ($TClipboard::Reads -eq $reads) 'served without reopening the clipboard' }
    if ($desktop) {
        Assert ([Windows.Forms.Clipboard]::GetText() -ceq $htmlText) 'the copy keeps its text'
        Assert ([Windows.Forms.Clipboard]::ContainsText([Windows.Forms.TextDataFormat]::Html)) 'Windows sees HTML Format'
    } else {
        $stored = $TClipboard::Current.GetData('HTML Format', $false).ToArray()
        Assert ($stored.Length -eq $cf.Length + 1 -and $stored[$cf.Length] -eq 0 -and [Convert]::ToBase64String([byte[]]$stored[0..($cf.Length - 1)]) -ceq $cfB64) 'HTML Format holds the bytes and a NUL'
    }
    # The stand-in Get-Clipboard (top) serves the text; the HTML is read from the clipboard.
    $script:fakeText = $htmlText
    $script:BvClipSeq = [uint32]4294967295; $script:BvClipImgSeq = [uint32]4294967295; $script:BvClipHtmlSeq = [uint32]4294967295
    Assert ((Run 'CLIPXH' '')[0] -ceq $wantXh) 'read again, the HTML and text are byte-identical'
    Assert ((Run 'CLIPX' '')[0] -ceq ('CLIPX 0 0 0 - - ' + (B64 $htmlText))) 'CLIPX keeps its fields'
    Copy-Text 'plain'
    Assert ((Run 'CLIPXH' '')[0] -ceq ('CLIPXH 0 0 0 - - 0 - ' + (B64 'plain'))) 'a text copy has no HTML part'
    $before = @($script:BvClipSeq, $script:BvClipCache, $script:BvClipHtmlPart)
    foreach ($bad in @(((B64 'x') + ' ' + [Convert]::ToBase64String((New-Object byte[] 4194305))), (B64 'x'), ((B64 'x') + ' !!'))) {
        $reply = Run 'CLIPSETH' $bad
        Assert ($reply.Count -eq 1 -and $reply[0] -clike 'ERR CLIPSETH *') "CLIPSETH refusal: $reply"
    }
    Assert ((@($script:BvClipSeq, $script:BvClipCache, $script:BvClipHtmlPart) -join '|') -ceq ($before -join '|')) 'a CLIPSETH refusal keeps the caches'

    # Files: an Explorer copy is CF_HDROP. CLIPXF lists each copied item that exists (top 1) and
    # everything below a copied folder (top 0, sorted, after its folder); a folder has 0 bytes.
    $filesDir = Join-Path $script:BvClipDir ([string][char]0xD30C + [char]0xC77C + ' files')
    $folder = Join-Path $filesDir 'a folder'
    [void][IO.Directory]::CreateDirectory((Join-Path $folder 'sub'))
    [IO.File]::WriteAllBytes((Join-Path $folder 'inner.txt'), [byte[]](7, 8, 9))
    $file = Join-Path $filesDir ([string][char]0xBCF4 + [char]0xACE0 + [char]0xC11C + ' 1.txt')
    [IO.File]::WriteAllBytes($file, [byte[]](1, 2, 3, 4, 5))
    Copy-Files @($file, $folder, (Join-Path $filesDir 'gone.txt'))
    $tick = { param($p) [IO.File]::GetLastWriteTimeUtc($p).Ticks }
    $inner = Join-Path $folder 'inner.txt'
    $list = "0|1|5|$(& $tick $file)|$file`n1|1|0|0|$folder`n0|0|3|$(& $tick $inner)|$inner`n1|0|0|0|$(Join-Path $folder 'sub')`n"
    $want = 'CLIPXF 0 0 0 - - 0 - 4 {0} ' -f [Convert]::ToBase64String($u8.GetBytes($list))
    $got = (Run 'CLIPXF' '')[0]
    Assert ($got -ceq $want) "CLIPXF lists the copied files: $got"
    Assert ((Run 'CLIPXH' '')[0] -ceq 'CLIPXH 0 0 0 - - 0 - ') 'CLIPXH keeps its fields'
    # The same copy after a same-size edit lists a new mtime, so the host fetches the new bytes.
    [IO.File]::WriteAllBytes($file, [byte[]](5, 4, 3, 2, 1))
    [IO.File]::SetLastWriteTimeUtc($file, [IO.File]::GetLastWriteTimeUtc($file).AddSeconds(1))
    Copy-Files @($file)
    $again = (Run 'CLIPXF' '')[0]
    Assert ($again -ceq ('CLIPXF 0 0 0 - - 0 - 1 {0} ' -f [Convert]::ToBase64String($u8.GetBytes("0|1|5|$(& $tick $file)|$file`n")))) "a same-size edit lists its new mtime: $again"
    # Past FilesMax (4096) entries the listing stops and names the count only.
    $many = Join-Path $filesDir 'many'
    [void][IO.Directory]::CreateDirectory($many)
    for ($i = 0; $i -lt 4100; $i++) { [IO.File]::WriteAllBytes((Join-Path $many "$i.txt"), [byte[]]@()) }
    Copy-Files @($many)
    $got = (Run 'CLIPXF' '')[0]
    Assert ($got -ceq 'CLIPXF 0 0 0 - - 0 - 4097 - ') "past FilesMax: $got"
    Copy-Text 'plain'
    Assert ((Run 'CLIPXF' '')[0] -ceq ('CLIPXF 0 0 0 - - 0 - 0 - ' + (B64 'plain'))) 'a text copy has no files part'

    # Mac to Windows files: the host PUTs each file below files\<copy>, then CLIPSETFILES makes the
    # copied items an Explorer copy (Preferred DropEffect copy, the names as text) that CLIPXF lists
    # back. The agent builds its paths with '\', which macOS keeps in names: there the folder
    # tree is flat, so the nested entries and the older copy's folder are checked on Windows only.
    $win = [IO.Path]::DirectorySeparatorChar -eq '\'
    # Older copies' folders, each last put on the clipboard some minutes ago: only the newest stays,
    # for a paste that may still read it.
    $older = @{ '6' = 1; '5' = 20; '4' = 2; '3' = 3; '2' = 4 }
    foreach ($copy in $older.Keys) {
        $dir = $script:BvClipDir + '\files\' + $copy
        [void][IO.Directory]::CreateDirectory($dir)
        if ($win) { [IO.Directory]::SetLastWriteTimeUtc($dir, [DateTime]::UtcNow.AddMinutes(-$older[$copy])) }
    }
    $root = $script:BvClipDir + '\files\7'
    $name = [string][char]0xBCF4 + [char]0xACE0 + [char]0xC11C + '.txt'
    [void][IO.Directory]::CreateDirectory($root + '\a folder')
    [IO.File]::WriteAllBytes($root + '\' + $name, [byte[]](1, 2, 3))
    [IO.File]::WriteAllBytes($root + '\a folder\inner.txt', [byte[]](4, 5))
    # Large PUT temporaries an agent stopped mid-file left in the copy's folders; a user's file of
    # another name stays.
    $stale = @(($root + '\.bridgevm-part-' + ('0' * 32)), ($root + '\a folder\.bridgevm-part-' + ('ab' * 16)))
    $users = $root + '\a folder\.bridgevm-part-' + ('CD' * 16)
    foreach ($path in $stale + $users) { [IO.File]::WriteAllBytes($path, [byte[]](0)) }
    $names = "$name`r`na folder"
    $reply = Run 'CLIPSETFILES' ('7 ' + (B64 "0|$name`n1|a folder`n0|a folder\inner.txt`n1|a folder\empty`n") + ' ' + (B64 $names))
    Assert ($reply.Count -eq 1 -and $reply[0] -ceq 'OK CLIPSETFILES 2') "CLIPSETFILES reply: $reply"
    Assert ([IO.Directory]::Exists($root + '\a folder\empty')) 'the listed empty folder exists'
    if ($win) {
        $left = @($stale | Where-Object { [IO.File]::Exists($_) })
        Assert ($left.Count -eq 0) "a large PUT's temporary stays in the pasted copy: $left"
        Assert ([IO.File]::Exists($users)) "a user's file of another name was deleted"
        [IO.File]::Delete($users)
    }
    if ($desktop) {
        $drop = @([Windows.Forms.Clipboard]::GetFileDropList())
        $effect = [Windows.Forms.Clipboard]::GetData('Preferred DropEffect').ToArray()
        $text = [Windows.Forms.Clipboard]::GetText()
    } else {
        $drop = @($TClipboard::Current.GetData('FileDrop', $true))
        $effect = $TClipboard::Current.GetData('Preferred DropEffect', $false).ToArray()
        $text = $TClipboard::Current.GetData('UnicodeText', $true)
    }
    Assert (($drop -join '|') -ceq ($root + '\' + $name + '|' + $root + '\a folder')) "the top-level items are the file drop: $drop"
    Assert (($effect -join ',') -eq '1,0,0,0') "Preferred DropEffect is copy: $effect"
    Assert ($text -ceq $names) 'the names come as text'
    $mtime = { param($p) & $tick (Get-IoPath $p) }
    $list = "0|1|3|$(& $mtime "$root\$name")|$root\$name`n1|1|0|0|$root\a folder`n"
    if ($win) {
        $list += "1|0|0|0|$root\a folder\empty`n0|0|2|$(& $mtime "$root\a folder\inner.txt")|$root\a folder\inner.txt`n"
        $kept = @('6', '5', '4', '3', '2' | Where-Object { [IO.Directory]::Exists($script:BvClipDir + '\files\' + $_) })
        Assert (($kept -join ',') -ceq '6') "only the newest older copy's folder stays: $kept"
    }
    $count = $list.Split("`n").Length - 1
    $want = 'CLIPXF 0 0 0 - - 0 - {0} {1} {2}' -f $count, [Convert]::ToBase64String($u8.GetBytes($list)), (B64 $names)
    $got = (Run 'CLIPXF' '')[0]
    Assert ($got -ceq $want) "CLIPXF lists the pushed files: $got"
    # Beside a good file, a path that leaves the copy's folder, a missing file or a bad copy number
    # refuses the whole copy and changes nothing.
    $outside = $script:BvClipDir + '\files\outside'
    foreach ($bad in @('1|..\outside', '1|a\..\..\outside', '0|\rooted.txt', '0|C:\Windows\win.ini', "0|$name`:stream",
            '0|gone.txt', '2|a folder', 'x')) {
        $copy = if ($bad -eq 'x') { 'x' } else { '7' }
        $reply = Run 'CLIPSETFILES' ($copy + ' ' + (B64 "0|$name`n$bad`n") + ' -')
        Assert ($reply.Count -eq 1 -and $reply[0] -clike 'ERR CLIPSETFILES *') "CLIPSETFILES refuses $bad : $reply"
    }
    Assert (-not [IO.Directory]::Exists($outside)) 'nothing is created outside the copy folder'
    Assert ((Run 'CLIPXF' '')[0] -ceq $want) 'a refusal keeps the clipboard'

    if ($desktop) {
        # Each clipboard call runs on a thread of its own. WinForms keeps a context with its own
        # thread handle for every thread that touches the clipboard until the thread disposes it;
        # no collection frees it. (Handles a collection frees are not counted.)
        $cs = [regex]::Match($source, "(?s)\`$script:BvClipTextSource = @'\r?\n(?<cs>.*?)\r?\n'@")
        Assert $cs.Success 'BvClipTextSource found'
        Add-Type -TypeDefinition $cs.Groups['cs'].Value -ReferencedAssemblies System.Windows.Forms
        $self = Get-Process -Id $PID
        function Get-LiveHandles { [GC]::Collect(); [GC]::WaitForPendingFinalizers(); [GC]::Collect(); Start-Sleep -Milliseconds 300; $self.Refresh(); $self.HandleCount }
        $handlesBefore = Get-LiveHandles
        for ($i = 0; $i -lt 200; $i++) { $w = 0; $hh = 0; [void][BridgeVM.BvClipImage]::Get([ref]$w, [ref]$hh) }
        for ($i = 0; $i -lt 200; $i++) { [BridgeVM.BvClipText]::Set("handles $i") }
        $kept = (Get-LiveHandles) - $handlesBefore
        Assert ($kept -lt 100) "400 clipboard calls kept $kept handles"
        Assert ([Windows.Forms.Clipboard]::GetText() -ceq 'handles 199') 'the last copy is on the clipboard'

        # CLIPCAPS PUSH starts the watcher. A read waiting on a synchronous handle
        # is cancelled once the clipboard changes; without a change it waits for
        # data, and bytes written after a cancel arrive whole.
        Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Threading;
namespace BridgeVM {
    public static class BvPushFixture {
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CreatePipe(out IntPtr r, out IntPtr w, IntPtr sa, uint size);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool WriteFile(IntPtr h, byte[] b, uint n, out uint w, IntPtr o);
        // A short-lived STA thread owns the copy, as the agent's CLIPSET does: an owner whose
        // thread then blocks (this session in Read) stalls every later copy for about 5 s.
        public static void CopyNow(string text) {
            Thread t = new Thread(() => System.Windows.Forms.Clipboard.SetText(text));
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            t.Join();
        }
        public static void CopyLater(string text, int ms) {
            Thread t = new Thread(() => { Thread.Sleep(ms); System.Windows.Forms.Clipboard.SetText(text); });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
        }
        public static void WriteLater(IntPtr h, byte[] data, int ms) {
            new Thread(() => { Thread.Sleep(ms); uint w; WriteFile(h, data, (uint)data.Length, out w, IntPtr.Zero); }).Start();
        }
    }
}
'@
        # Earlier cases copied from this session's thread; hand the clipboard to an ended one
        # before the watcher starts.
        [BridgeVM.BvPushFixture]::CopyNow('push-0')
        Start-Sleep -Milliseconds 1000
        $caps = Run 'CLIPCAPS' 'PUSH'
        Assert ($caps.Count -eq 1 -and $caps[0] -ceq ('CLIPCAPS IMAGE_PNG ' + (B64 $script:BvClipDir) + ' CF_HTML CF_HDROP CLIPSETFILES CLIPPUSH')) "CLIPCAPS PUSH: $caps"
        Assert $script:BvClipPush 'CLIPCAPS PUSH turns notices on'
        $r = [IntPtr]::Zero; $w = [IntPtr]::Zero
        Assert ([BridgeVM.BvPushFixture]::CreatePipe([ref]$r, [ref]$w, [IntPtr]::Zero, 0)) 'CreatePipe'
        $buf = New-Object byte[] 64
        $clock = [Diagnostics.Stopwatch]::StartNew()
        [BridgeVM.BvPushFixture]::CopyLater('push-1', 300)
        do { $got = [BridgeVM.BvClipWatch]::Read($r, $buf) } while ($got -eq -5)  # Who draws the pointer, not the clipboard.
        $ms = $clock.ElapsedMilliseconds
        Assert ($got -eq -1 -and $ms -ge 250 -and $ms -lt 3000) "a clipboard change cancels the waiting read: $got after $ms ms"
        # One copy can move the sequence number again a little later (clipboard
        # history), so let it settle; any late notice still must not lose bytes.
        Start-Sleep -Milliseconds 1000
        $clock.Restart()
        [BridgeVM.BvPushFixture]::WriteLater($w, [Text.Encoding]::ASCII.GetBytes("PING`n"), 500)
        do { $got = [BridgeVM.BvClipWatch]::Read($r, $buf) } while ($got -eq -1)
        $ms = $clock.ElapsedMilliseconds
        Assert ($got -eq 5 -and [Text.Encoding]::ASCII.GetString($buf, 0, 5) -ceq "PING`n" -and $ms -ge 450) "the read waits for data and gets it whole: $got after $ms ms"
        $caps = Run 'CLIPCAPS' ''
        Assert (-not $script:BvClipPush -and $caps[0] -cnotlike '*CLIPPUSH*') 'a bare CLIPCAPS turns notices off'
    } else {
        $rejected = $false
        try { Add-Type -TypeDefinition $script:BvClipWatchSource -CompilerOptions '/langversion:5' -ErrorAction Stop } catch { $rejected = $_ }
        Assert ($rejected -eq $false) "BvClipWatch compiles as C# 5: $rejected"
    }
} finally {
    Remove-Item -LiteralPath $script:BvClipDir -Recurse -Force -ErrorAction SilentlyContinue
    # macOS keeps the agent's '\' paths as names beside the test folder.
    $leaf = [IO.Path]::GetFileName($script:BvClipDir)
    foreach ($left in [IO.Directory]::GetFileSystemEntries([IO.Path]::GetTempPath(), $leaf + '?*')) {
        if ([IO.Directory]::Exists($left)) { [IO.Directory]::Delete($left, $true) } else { [IO.File]::Delete($left) }
    }
}
$mode = if ($desktop) { 'Windows PowerShell, real clipboard' } else { 'PowerShell 7, C# 5 with a stand-in clipboard' }
Write-Output "bvagent clipboard images: PASS ($mode)"
