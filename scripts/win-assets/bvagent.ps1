# BridgeVM guest agent - runs host commands over the virtio-serial port.
# No compiled binary: PowerShell + kernel32/cfgmgr32 P/Invoke. Uses RAW IntPtr
# handles (SafeFileHandle mis-reports INVALID_HANDLE_VALUE as valid on
# Win-ARM64 / PS 5.1) with a manual INVALID_HANDLE_VALUE check. The port is
# opened by discovering the vioser device-interface path (GUID_VIOSERIAL_PORT),
# not a fixed \\.\Global\<name> symlink (that symlink only exists if PORT_NAME
# was processed, and was failing with GetLastError=203). Line protocol (ASCII,
# \n-terminated):
#   host->guest:  RUN <base64(utf8 cmd)>\n | PS <base64(utf8 script)>\n | PING\n
#   guest->host:  READY <hostname>\n | OUT <exit> <base64(utf8 out)>\n |
#                 OUTBEG <exit> <bytes> <chunks>\n |
#                 OUTCHUNK <seq> <base64(raw)>\n | OUTEND <chunks>\n | PONG\n
# Reader note: PowerShell 5.1 P/Invoke marshaling is very expensive per call,
# so reading one byte at a time makes multi-KB CLIPSET / PUT protocol lines
# stall the channel for tens of seconds. Read-Line therefore reads up to 16 KiB
# per ReadFile call, decodes ASCII slices natively, queues complete LF-terminated
# lines, and keeps a trailing partial line across idle polls.
$ErrorActionPreference = 'Continue'

$bvLog = 'C:\bvagent.log'
function Log([string]$m) {
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
    try { Add-Content -LiteralPath $bvLog -Value "$ts pid=$PID $m" -ErrorAction SilentlyContinue } catch { }
}
# The log keeps its last few MB: one past 8 MB moves to bvagent.log.old at start.
try {
    if ((Get-Item -LiteralPath $bvLog -ErrorAction Stop).Length -gt 8MB) {
        Move-Item -LiteralPath $bvLog -Destination ($bvLog + '.old') -Force -ErrorAction Stop
    }
} catch { }

# Single-instance guard, decided BEFORE any port access. A duplicate exits
# without opening; the winner opens once and never exits, holding the mutex and
# the port for the session. (.NET doesn't grant ownership when merely opening an
# existing named mutex, so a duplicate has nothing to release.)
$bvCreated = $false
$bvMutex = New-Object System.Threading.Mutex($true, 'Global\BridgeVMAgentSingleton', [ref]$bvCreated)
Log "AGENT START (singleton) created=$bvCreated"
if (-not $bvCreated) {
    Log 'AGENT DUPLICATE - exiting without opening the port'
    exit 0
}
$script:BvMutexKeepAlive = $bvMutex

# vioser port device-interface class GUID (public.h GUID_VIOSERIAL_PORT).
$PortGuid = [System.Guid]'6FDE7521-1B65-48AE-B628-80BE62016026'
# IOCTL_GET_INFORMATION_BUFFERED: CTL_CODE(FILE_DEVICE_UNKNOWN=0x22, 0x800,
# METHOD_BUFFERED=0, FILE_ANY_ACCESS=0). Returns VIRTIO_PORT_INFO
# { UINT Id; BOOLEAN OutVqFull; BOOLEAN HostConnected; BOOLEAN GuestConnected;
#   CHAR Name[1]; } - default packing: Id@0-3, OutVqFull@4, HostConnected@5,
# GuestConnected@6, Name@7.
$IOCTL_GET_INFORMATION_BUFFERED = 0x222000

$sig = @'
[DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
public static extern IntPtr CreateFile(string n, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr templ);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool ReadFile(IntPtr h, byte[] buf, uint toRead, out uint read, IntPtr overlapped);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool WriteFile(IntPtr h, byte[] buf, uint toWrite, out uint written, IntPtr overlapped);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool DeviceIoControl(IntPtr h, uint code, IntPtr inBuf, uint inSize, byte[] outBuf, uint outSize, out uint returned, IntPtr overlapped);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool CloseHandle(IntPtr h);
[DllImport("cfgmgr32.dll", EntryPoint="CM_Get_Device_Interface_List_SizeW", CharSet=CharSet.Unicode)]
public static extern int CM_Get_Device_Interface_List_Size(out uint size, ref System.Guid guid, IntPtr deviceID, uint flags);
[DllImport("cfgmgr32.dll", EntryPoint="CM_Get_Device_Interface_ListW", CharSet=CharSet.Unicode)]
public static extern int CM_Get_Device_Interface_List(ref System.Guid guid, IntPtr deviceID, byte[] buffer, uint bufferLen, uint flags);
[DllImport("user32.dll")]
public static extern uint GetClipboardSequenceNumber();
'@
$K = Add-Type -MemberDefinition $sig -Name 'BvKernel32' -Namespace 'BridgeVM' -PassThru

# Keep the already-live-proven channel interop above isolated from the optional
# window API. After the nested delegate/struct declarations were added to
# -MemberDefinition, the live agent produced no return value from its native
# calls and even the CreateFile(ntdll.dll) sanity probe failed before it could
# open the virtio-serial port. Keep a complete window type definition outside
# that measured failure boundary without changing the channel type's shape.
$windowSig = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
namespace BridgeVM {
    public static class BvWindow {
        [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hWnd, int attr, out BvRect rect, int size);
        [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out BvRect rect);
        [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int w, int h, uint flags);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hWnd);
        [DllImport("user32.dll")] static extern void mouse_event(uint flags, uint x, uint y, uint data, IntPtr extra);
        [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hWnd, int cmd);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string title);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
        [StructLayout(LayoutKind.Sequential)] public struct BvRect { public int Left, Top, Right, Bottom; }

        // SWP_NOZORDER(0x4) | SWP_NOACTIVATE(0x10) | SWP_ASYNCWINDOWPOS(0x4000): posted to the window's thread,
        // so an app that hangs cannot stall the agent's command loop.
        public const uint SetBoundsFlags = 0x4014;

        // WINFOCUS. Windows lets only the program with the last input change the front window, so it refuses this right
        // after an app opened, and the next text went to that app. An empty mouse event is input.
        public static bool Focus(IntPtr hWnd) {
            if (SetForegroundWindow(hWnd)) return true;
            mouse_event(0, 0, 0, 0, IntPtr.Zero);
            return SetForegroundWindow(hWnd);
        }

        // WINBOUNDS: x y w h are the visible frame WINLIST reports (DWM extended frame bounds, physical
        // pixels), so the window rect gets the invisible resize border back around it. Per-monitor aware
        // v2 for this call only, as WINLIST: GetWindowRect and SetWindowPos then use physical pixels too.
        public static bool SetBounds(IntPtr hWnd, int x, int y, int w, int h) {
            IntPtr previous = IntPtr.Zero;
            try { previous = SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
            try {
                BvRect outer, frame;
                if (GetWindowRect(hWnd, out outer) && DwmGetWindowAttribute(hWnd, 9, out frame, 16) == 0) {
                    x -= frame.Left - outer.Left;
                    y -= frame.Top - outer.Top;
                    w += (frame.Left - outer.Left) + (outer.Right - frame.Right);
                    h += (frame.Top - outer.Top) + (outer.Bottom - frame.Bottom);
                }
                return SetWindowPos(hWnd, IntPtr.Zero, x, y, w, h, SetBoundsFlags);
            } finally {
                if (previous != IntPtr.Zero) SetThreadDpiAwarenessContext(previous);
            }
        }

        // SHELLBAR: the taskbars hidden (SW_HIDE) or shown without activation (SW_SHOWNA), posted so a
        // busy Explorer cannot hold the agent. The count of taskbar windows found.
        public static int ShowShellBars(bool show) {
            BarsHidden = !show;
            int found = 0;
            foreach (string name in new string[] { "Shell_TrayWnd", "Shell_SecondaryTrayWnd" }) {
                for (IntPtr bar = FindWindowEx(IntPtr.Zero, IntPtr.Zero, name, null); bar != IntPtr.Zero; bar = FindWindowEx(IntPtr.Zero, bar, name, null)) {
                    if (ShowWindowAsync(bar, show ? 8 : 0)) found++;
                }
            }
            return found;
        }

        // SHELLBAR hide in force, until a show: Explorer started again (a crash, an installer) shows a new taskbar,
        // which App Windows showed inside the app windows over the bottom of the screen (seen live). The window watch's
        // next notice hides it again, with its space (Read-Line). Whether a taskbar is shown; tests replace it.
        public static bool BarsHidden;
        public static Func<bool> ShellBarShown = delegate {
            foreach (string name in new string[] { "Shell_TrayWnd", "Shell_SecondaryTrayWnd" }) {
                for (IntPtr bar = FindWindowEx(IntPtr.Zero, IntPtr.Zero, name, null); bar != IntPtr.Zero; bar = FindWindowEx(IntPtr.Zero, bar, name, null)) {
                    if (IsWindowVisible(bar)) return true;
                }
            }
            return false;
        };

        // A hidden taskbar is still an appbar that keeps its work area (a maximized app stopped 46 px
        // short of the bottom, and SPI_SETWORKAREA loses to it), so SHELLBAR hide also turns auto-hide on,
        // one setting for every taskbar, but only when it is off: BarStateFile records the state found,
        // and SHELLBAR show and the agent's start set it back. Auto-hide already on is never changed.
        public static string BarStateFile;
        // ABM_GETSTATE(4) and ABM_SETSTATE(10); -1 or false when no taskbar answers. Tests replace them.
        public static Func<int> GetBarState = delegate { return AppBar(4, 0); };
        public static Func<int, bool> SetBarState = delegate(int state) { return AppBar(10, state) > 0; };
        static bool giveBackPending;

        public static void TakeBarSpace() {
            giveBackPending = false;
            try {
                if (BarStateFile == null) return;
                int state = GetBarState();
                if (state < 0 || (state & 1) != 0) return;
                // Recorded first: an agent stopped right after the change still finds what to set back.
                Directory.CreateDirectory(Path.GetDirectoryName(BarStateFile));
                File.WriteAllText(BarStateFile, state.ToString());
                SetBarState(state | 1);
            } catch (Exception) { }
        }

        // A record that cannot be read yet (another process has it open) or a taskbar that does not answer
        // yet (Explorer still starting at logon) keeps the file, and RetryGiveBack, on the agent's idle
        // polls, tries again until the taskbar answers or a hide comes first.
        public static void GiveBackBarSpace() {
            giveBackPending = false;
            try {
                if (BarStateFile == null || !File.Exists(BarStateFile)) return;
                giveBackPending = true;
                int state;
                int.TryParse(File.ReadAllText(BarStateFile), out state);
                if (!SetBarState(state & ~1)) return;
                giveBackPending = false;
                File.Delete(BarStateFile);
            } catch (Exception) { }
        }
        public static void RetryGiveBack() { if (giveBackPending) GiveBackBarSpace(); }

        [DllImport("shell32.dll")] static extern UIntPtr SHAppBarMessage(uint msg, ref AppBarData data);
        [StructLayout(LayoutKind.Sequential)] struct AppBarData { public int cbSize; public IntPtr hWnd; public uint uCallbackMessage, uEdge; public BvRect rc; public IntPtr lParam; }
        // SHAppBarMessage waits for Explorer, so it gets two seconds on a thread of its own; a call still
        // waiting then (no new one starts until it ends), or no taskbar at all, counts as unanswered (-1).
        static Thread barCall;
        static int AppBar(uint msg, int state) {
            IntPtr tray = FindWindowEx(IntPtr.Zero, IntPtr.Zero, "Shell_TrayWnd", null);
            if ((barCall != null && barCall.IsAlive) || tray == IntPtr.Zero) return -1;
            int answer = -1;
            barCall = new Thread(delegate() {
                try {
                    AppBarData data = new AppBarData();
                    data.cbSize = Marshal.SizeOf(typeof(AppBarData));
                    data.hWnd = tray;
                    data.lParam = new IntPtr(state);
                    answer = (int)SHAppBarMessage(msg, ref data).ToUInt64();
                } catch (Exception) { }
            });
            barCall.IsBackground = true;
            barCall.Start();
            return barCall.Join(2000) ? answer : -1;
        }
    }
}
'@
$W = $null
try {
    Add-Type -TypeDefinition $windowSig -ErrorAction Stop
    $W = [BridgeVM.BvWindow]
} catch {
    Log ("WINDOW API init FAILED: " + $_.Exception.Message)
}
# SHELLBAR hide lasts only while its agent runs: whatever stopped the previous one (an update, a
# crash), this one starts with the taskbars shown and auto-hide as SHELLBAR hide found it (TakeBarSpace),
# and the host hides them again if it still wants.
if ($null -ne $W) {
    try {
        $W::BarStateFile = [IO.Path]::Combine($env:LOCALAPPDATA, 'BridgeVM', 'taskbar-autohide.restore')
        if ([IO.File]::Exists($W::BarStateFile)) {
            $W::GiveBackBarSpace()
            Log ('TASKBAR auto-hide given back at start: ' + -not [IO.File]::Exists($W::BarStateFile))
        }
    } catch { }
    try { [void]$W::ShowShellBars($true) } catch { }
}

# Optional inventory support must not break the resident command channel.
$bvInventoryErrorAction = $ErrorActionPreference
try {
    $ErrorActionPreference = 'Stop'
    . (Join-Path $PSScriptRoot 'bvagent-window-inventory.ps1')
    if ($null -eq (Get-Command Get-BvWindowInventoryLines -CommandType Function -ErrorAction SilentlyContinue)) {
        throw 'window-inventory-function-missing'
    }
} catch {
    Log ('WINDOW INVENTORY unavailable: ' + $_.Exception.Message)
    function Get-BvWindowInventoryLines { throw 'window-inventory-unavailable' }
    function Get-BvWindowIcon { return @{ Exit = 1; Out = 'none' } }
    function Invoke-BvControls { return @{ Exit = 1; Out = 'ERR unavailable' } }
} finally {
    $ErrorActionPreference = $bvInventoryErrorAction
}

# Optional input support must not break the resident command channel.
try {
    . (Join-Path $PSScriptRoot 'bvagent-input.ps1')
} catch {
    Log ('INPUT API unavailable: ' + $_.Exception.Message)
    function Invoke-UnicodeInput([string]$Request, [scriptblock]$Sender = $null, [bool]$KeyInput = $false) {
        return @{ Exit = 1; Out = 'BVINPUT_FAILED unavailable' }
    }
}

function Get-InputCapabilities([string]$Request) {
    try {
        $probe = Invoke-UnicodeInput ($Request + ' YQ==') { param($text) [uint32]2 }
        if ($probe.Exit -ne 0) { throw 'input-support-unavailable' }
        [BridgeVM.BvUnicodeInput]::ReleaseHeld()
        # The input sources install as one set with this script, so what they build is known here. Hosts ask for these by name.
        $keySupport = -join (@('KEYS {0} SHIFT_ENTER_SPACE', 'CHORDS {0} CTRL_SHIFT_CHORDS', 'CHORDS {0} MODIFIER_CHORDS', 'KEYS {0} PRINTSCREEN',
            'KEYS {0} HOLD', 'POINTER {0} SCROLL_UNITS', 'POINTER {0} MODIFIERS', 'POINTER {0} MIDDLE', 'POINTER {0} XBUTTONS',
            'POINTER {0} DOUBLECLICK', 'POINTER {0} RELATIVE', 'KEYS {0} PHYSICAL') | ForEach-Object { "`nBVINPUT_" + ($_ -f $Request) })
        # The text caret query (CARET, Get-BvCaret), once its helper compiled.
        try { if (Initialize-BvCaret) { $keySupport += "`nBVINPUT_TEXT $Request CARET" } } catch { }
        # Queued committed-text dispatch is optional; older hosts ignore the marker.
        if (('BridgeVM.BvTextPackets' -as [type]) -and (Test-Path -LiteralPath (Join-Path $script:BvInputSourceRoot 'bvagent-text-packets-arm64.dll'))) {
            $keySupport += "`nBVINPUT_TEXT $Request QUEUED_DISPATCH`nBVINPUT_TEXT $Request FALLBACK"
        }
        $keySupport += "`nBVINPUT_POINTER $Request DRAG"
        # What the host needs to type at the sign-in screen, where this agent cannot (DescribeKeyboard).
        $keyboard = [BridgeVM.BvUnicodeInput]::SignInKeyboard()
        $keySupport += "`nBVINPUT_LAYOUT $Request " + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($keyboard))
        return @{ Exit = 0; Out = (('BVINPUT_CAPS {0} 3 TEXTINPUT KEYINPUT POINTERINPUT 65536' -f $Request) + $keySupport) }
    } catch {
        return @{ Exit = 1; Out = 'BVINPUT_CAPS_FAILED unavailable' }
    }
}

# >>> display verbs (DISPLAYMODE <w> <h>, DISPLAYSCALE <p>)
# The probe's desktop switch and display scale (agent_console desktop_switch.rs
# and desktop_scale.rs) came as RUN powershell lines, and each paid a process
# start and a C# compile: about 0.7 s of every live resize, twice with a scale.
# These verbs run the same C#, compiled once in this process on first use. The
# sources below are the probe's SCRIPT_BODY, one concat! piece per line, and
# its display_verbs_tests.rs keeps them identical. Each Run starts with a fresh
# Scan (or path query), so a resident class behaves as a new process did. The
# reply is framed like a RUN's, OUT 0 <b64(line + CRLF)>, the CRLF Out-String
# added, so run.log keeps the same BVDISPLAY and BVDPI lines. ERR <verb>
# args|unavailable|failed (details in the log) makes the host use RUN instead.
$script:BvDisplaySource = @{
    'DISPLAYMODE' = @'
using System;using System.Collections.Generic;using System.Runtime.InteropServices;using System.Threading;
[module:DefaultCharSet(CharSet.Unicode)]public static class BvD{const string U="user32.dll";
[DllImport(U)]static extern bool EnumDisplayDevicesW(string d,int i,byte[] b,int f);
[DllImport(U)]static extern bool EnumDisplaySettingsW(string d,int i,byte[] m);
[DllImport(U)]static extern int ChangeDisplaySettingsExW(string d,byte[] m,IntPtr w,int f,IntPtr l);
[DllImport(U)]static extern int QueryDisplayConfig(int f,ref int p,byte[] a,ref int m,byte[] b,IntPtr t);
[DllImport(U)]static extern int SetDisplayConfig(int p,byte[] a,int m,byte[] b,int f);
static string V,Pr;static bool A;static List<string> O;
static int G(byte[] b,int o){return BitConverter.ToInt32(b,o);}
static void P(byte[] b,int o,int v){BitConverter.GetBytes(v).CopyTo(b,o);}
static string T(byte[] b,int o,int n){return System.Text.Encoding.Unicode.GetString(b,o,n).Split((char)0)[0];}
static byte[] M(string d,int i){var m=new byte[220];m[68]=220;return EnumDisplaySettingsW(d,i,m)?m:null;}
static string S(string d){var m=M(d,-1);return m==null?"none":G(m,172)+"x"+G(m,176);}
static int C(string d,byte[] m,int f){return ChangeDisplaySettingsExW(d,m,IntPtr.Zero,f,IntPtr.Zero);}
static void Scan(){V=null;Pr="none";A=false;O=new List<string>();
for(int i=0;;i++){var b=new byte[840];P(b,0,840);if(!EnumDisplayDevicesW(null,i,b,0))return;
string n=T(b,4,64);int f=G(b,324);
if(V==null&&T(b,328,256).Contains("VEN_1AF4&DEV_1050")){V=n;A=(f&1)!=0;}else if((f&1)!=0)O.Add(n);
if((f&4)!=0)Pr=n;}}
static string Force(int w,int h){string s="";for(int k=A&&O.Count==0?0:1;k<2;k++){int p=16,m=32;
var a=new byte[p*72];var b=new byte[m*64];QueryDisplayConfig(2,ref p,a,ref m,b,IntPtr.Zero);
if(k==0){for(int i=0;i<m;i++)if(G(b,i*64)==1){P(b,i*64+16,w);P(b,i*64+20,h);}for(int i=0;i<p;i++)P(a,i*72+32,-1);}
int r=SetDisplayConfig(p,a,m,b,0x80|0x20|0x400|0x1000);s+=r+";";if(r==0)break;}return s;}
public static string Run(int w,int h){
Scan();string t=V,want=w+"x"+h,before=S(t),res="not_listed",force="none",lay="none";var det=new List<string>();
var cur=V!=null&&A?M(V,-1):null;
if(cur!=null&&O.Count>0){P(cur,72,0x20);P(cur,76,0);P(cur,80,0);lay=""+C(V,cur,0x10000011);
foreach(var o in O){var z=new byte[220];z[68]=220;P(z,72,0x180020);det.Add(o+"="+C(o,z,0x10000001));}
lay+="/"+C(null,null,0);Scan();}
var end=DateTime.Now.AddSeconds(10);
if(t==null){res="0";if(S(t)!=want){var m=M(null,-1);P(m,72,0x180000);P(m,172,w);P(m,176,h);res=""+C(null,m,1);}}
else while(true){byte[] f=null;for(int n=0;f==null;n++){var m=M(t,n);if(m==null)break;if(G(m,172)==w&&G(m,176)==h)f=m;}
res=f==null?"not_listed":""+C(t,f,1);if(res=="0"&&S(t)==want||DateTime.Now>end)break;
force=Force(w,h);Thread.Sleep(400);}
Scan();
return "BVDISPLAY target="+want+" virtio="+(t==null?"none":"found")+" before="+before+" after="+S(t)+" primary="+Pr+" layout="+lay+" detached="+(det.Count==0?"none":string.Join(",",det))+" force="+force+" result="+res;}}
'@
    'DISPLAYSCALE' = @'
using System;using System.Runtime.InteropServices;
public static class BvS{const string U="user32.dll";
[DllImport(U)]static extern int QueryDisplayConfig(int f,ref int p,byte[] a,ref int m,byte[] b,IntPtr t);
[DllImport(U)]static extern int DisplayConfigGetDeviceInfo(byte[] r);
[DllImport(U)]static extern int DisplayConfigSetDeviceInfo(byte[] r);
static int[] L={100,125,150,175,200,225,250,300,350,400,450,500};static byte[] S=new byte[12];
static int G(byte[] b,int o){return BitConverter.ToInt32(b,o);}
static byte[] Q(int t,int n){var r=new byte[n];BitConverter.GetBytes(t).CopyTo(r,0);BitConverter.GetBytes(n).CopyTo(r,4);S.CopyTo(r,8);return r;}
static int[] D(){var r=Q(-3,32);return DisplayConfigGetDeviceInfo(r)==0?new[]{G(r,20),G(r,24),G(r,28)}:null;}
static int X(int i){return L[Math.Max(0,Math.Min(i,L.Length-1))];}
public static string Run(int w){int p=16,m=32;var a=new byte[p*72];var b=new byte[m*64];bool v=false;
if(QueryDisplayConfig(2,ref p,a,ref m,b,IntPtr.Zero)==0)for(int i=0;i<p&&!v;i++){Array.Copy(a,i*72,S,0,12);var r=Q(4,276);
v=DisplayConfigGetDeviceInfo(r)==0&&System.Text.Encoding.Unicode.GetString(r,20,256).ToUpperInvariant().Contains("VEN_1AF4&DEV_1050");}
var d=v?D():null;
if(d==null)return "BVDPI target="+w+" before=none after=none rec=none max=none result="+(v?"get_failed":"no_display");
int z=-d[0],k=d[1],t=Math.Max(0,Math.Min(Array.IndexOf(L,w),z+d[2]));string res="0";
if(t-z!=k){var r=Q(-4,24);BitConverter.GetBytes(t-z).CopyTo(r,20);res=""+DisplayConfigSetDeviceInfo(r);}
var e=D();
return "BVDPI target="+w+" before="+X(z+k)+" after="+(e==null?"none":""+X(z+e[1]))+" rec="+X(z)+" max="+X(z+d[2])+" result="+res;}}
'@
}
$script:BvDisplayReady = @{}
$script:BvDisplayScales = @('100', '125', '150', '175', '200', '225', '250', '300', '350', '400', '450', '500')
# Whether Windows has the second display (DISPLAY2). Its class is in the input sources, which the first input
# request compiles.
function Test-BvSecondDisplay {
    if (-not ('BridgeVM.SecondDisplay' -as [type])) { [void](Get-InputCapabilities ([string][guid]::NewGuid())) }
    return ('BridgeVM.SecondDisplay' -as [type]) -and [BridgeVM.SecondDisplay]::Present()
}
# $Call stands in for the native Run in the contract (scripts/test-bvagent-display-verbs.ps1).
function Invoke-BvDisplay([string]$Verb, [string]$Arg, [scriptblock]$Call = $null) {
    $values = $null
    if ($Verb -ceq 'DISPLAYMODE' -and $Arg -cmatch '^([1-9][0-9]{2,4}) ([1-9][0-9]{2,4})\z') {
        $width = [int]$Matches[1]; $height = [int]$Matches[2]
        if ($width -ge 320 -and $width -le 16384 -and $height -ge 320 -and $height -le 16384) { $values = @($width, $height) }
    } elseif ($Verb -ceq 'DISPLAYSCALE' -and $script:BvDisplayScales -ccontains $Arg) {
        $values = @([int]$Arg)
    }
    if ($null -eq $values) { return "ERR $Verb args" }
    if ($null -eq $script:BvDisplayReady[$Verb]) {
        try {
            Add-Type -TypeDefinition $script:BvDisplaySource[$Verb] -ErrorAction Stop
            $script:BvDisplayReady[$Verb] = $true
        } catch {
            $script:BvDisplayReady[$Verb] = $false
            Log ("$Verb compile failed: " + $_.Exception.Message)
        }
    }
    if (-not $script:BvDisplayReady[$Verb]) { return "ERR $Verb unavailable" }
    try {
        if ($null -eq $Call) {
            # With a second display the first one's size leaves that one attached, and its scale is told apart from
            # that one's (bvagent-pointer-input.cs).
            $two = Test-BvSecondDisplay
            $Call = if ($two -and $Verb -ceq 'DISPLAYSCALE') { { param($v) [BridgeVM.SecondDisplay]::SetScale($false, $v[0]) } } elseif ($two) { { param($v) [BridgeVM.SecondDisplay]::SetFirstMode($v[0], $v[1]) } } elseif ($Verb -ceq 'DISPLAYMODE') { { param($v) [BvD]::Run($v[0], $v[1]) } } else { { param($v) [BvS]::Run($v[0]) } }
        }
        return @{ Exit = 0; Out = ([string](& $Call $values)) + "`r`n" }
    } catch {
        Log ("$Verb failed: " + $_.Exception.Message)
        return "ERR $Verb failed"
    }
}

# >>> guest text caret (CARET)
# Where the foreground app's text caret is, so the host can put its composing-
# text window and the Mac IME's candidates there (HvfGuestCaret.swift). One
# reply line, BVCARET <x> <y> <w> <h> in physical virtual-desktop pixels, or
# BVCARET none: the system caret (GetGUIThreadInfo, mapped in the caret
# window's own DPI context), else the focus window's MSAA caret object
# (OBJID_CARET: Chromium and other apps without a system caret). The query
# runs on a worker joined for 200 ms, at most one at a time, so a hung app
# cannot hold this loop. Compiled once in this process on the first INPUTCAPS
# or CARET; INPUTCAPS advertises BVINPUT_TEXT <id> CARET only once it compiled.
$script:BvCaretSource = @'
using System;
using System.Runtime.InteropServices;
using System.Threading;
namespace BridgeVM {
    public static class BvCaret {
        [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
        [StructLayout(LayoutKind.Sequential)] public struct Point { public int X, Y; }
        [StructLayout(LayoutKind.Sequential)] public struct GuiThreadInfo {
            public int Size, Flags;
            public IntPtr Active, Focus, Capture, MenuOwner, MoveSize, Caret;
            public Rect CaretRect;
        }
        // IAccessible's vtable up to accLocation, its 16th method after IDispatch's; the slots before it are never called.
        [ComImport, Guid("618736E0-3C3D-11CF-810C-00AA00389B71"), InterfaceType(ComInterfaceType.InterfaceIsDual)]
        public interface IAccessible {
            void Slot0(); void Slot1(); void Slot2(); void Slot3(); void Slot4(); void Slot5(); void Slot6(); void Slot7();
            void Slot8(); void Slot9(); void Slot10(); void Slot11(); void Slot12(); void Slot13(); void Slot14();
            void accLocation(out int left, out int top, out int width, out int height, [MarshalAs(UnmanagedType.Struct)] object child);
        }
        [DllImport("user32.dll")] static extern bool GetGUIThreadInfo(uint thread, ref GuiThreadInfo info);
        [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr hwnd, ref Point point);
        [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
        [DllImport("user32.dll")] static extern IntPtr GetWindowDpiAwarenessContext(IntPtr hwnd);
        [DllImport("user32.dll")] static extern bool LogicalToPhysicalPointForPerMonitorDPI(IntPtr hwnd, ref Point point);
        [DllImport("oleacc.dll")] static extern int AccessibleObjectFromWindow(IntPtr hwnd, uint id, ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object accessible);
        static Thread worker;

        public static string Find(int timeoutMs) {
            if (worker != null && worker.IsAlive) return "BVCARET none";
            string found = null;
            Thread thread = new Thread(delegate () { try { found = Locate(); } catch (Exception) { } });
            thread.IsBackground = true;
            worker = thread;
            thread.Start();
            if (!thread.Join(timeoutMs)) return "BVCARET none";
            return found ?? "BVCARET none";
        }

        static string Locate() {
            // Physical pixels, the guest framebuffer's: per-monitor aware v2 (Windows 10 1703 and later).
            try { SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch (Exception) { }
            GuiThreadInfo info = new GuiThreadInfo();
            info.Size = Marshal.SizeOf(typeof(GuiThreadInfo));
            if (!GetGUIThreadInfo(0, ref info)) return null;
            if (info.Caret != IntPtr.Zero) {
                string line = FromClient(info.Caret, info.CaretRect);
                if (line != null) return line;
            }
            IntPtr focus = info.Focus != IntPtr.Zero ? info.Focus : info.Active;
            return focus == IntPtr.Zero ? null : FromAccessible(focus);
        }

        // rcCaret is in the caret window's client coordinates, as that app sees them: map them to the screen in the
        // window's DPI context, then to physical pixels (no change for a per-monitor aware app).
        static string FromClient(IntPtr hwnd, Rect rect) {
            Point a = new Point(), b = new Point();
            a.X = rect.Left; a.Y = rect.Top; b.X = rect.Right; b.Y = rect.Bottom;
            IntPtr previous = IntPtr.Zero;
            try { previous = SetThreadDpiAwarenessContext(GetWindowDpiAwarenessContext(hwnd)); } catch (Exception) { }
            bool mapped = ClientToScreen(hwnd, ref a) && ClientToScreen(hwnd, ref b);
            if (previous != IntPtr.Zero) SetThreadDpiAwarenessContext(previous);
            if (!mapped) return null;
            Point pa = a, pb = b;
            try {
                if (LogicalToPhysicalPointForPerMonitorDPI(hwnd, ref pa) && LogicalToPhysicalPointForPerMonitorDPI(hwnd, ref pb)) { a = pa; b = pb; }
            } catch (Exception) { }
            return Line(a.X, a.Y, b.X - a.X, b.Y - a.Y);
        }

        static string FromAccessible(IntPtr hwnd) {
            Guid iid = typeof(IAccessible).GUID;
            object found;
            if (AccessibleObjectFromWindow(hwnd, 0xFFFFFFF8, ref iid, out found) != 0 || found == null) return null;
            try {
                IAccessible caret = found as IAccessible;
                if (caret == null) return null;
                int x, y, w, h;
                caret.accLocation(out x, out y, out w, out h, 0);
                return Line(x, y, w, h);
            } finally { Marshal.ReleaseComObject(found); }
        }

        static string Line(int x, int y, int w, int h) {
            if (x < 0 || y < 0 || w < 0 || h <= 0 || x > 16384 || y > 16384 || w > 16384 || h > 16384) return null;
            return "BVCARET " + x + " " + y + " " + w + " " + h;
        }
    }
}
'@
$script:BvCaretReady = $null
function Initialize-BvCaret {
    if ($null -eq $script:BvCaretReady) {
        try {
            Add-Type -TypeDefinition $script:BvCaretSource -ErrorAction Stop
            $script:BvCaretReady = $true
        } catch {
            $script:BvCaretReady = $false
            Log ('CARET compile failed: ' + $_.Exception.Message)
        }
    }
    return $script:BvCaretReady
}
# $Call stands in for the native Find in the contract (tests/integration/agent-caret-contract.ps1).
function Get-BvCaret([scriptblock]$Call = $null) {
    if (-not (Initialize-BvCaret)) { return @{ Exit = 1; Out = 'BVCARET unavailable' } }
    try {
        if ($null -eq $Call) { $Call = { [BridgeVM.BvCaret]::Find(200) } }
        $line = [string](& $Call)
        if ($line -cmatch '^BVCARET (none|[0-9]{1,5} [0-9]{1,5} [0-9]{1,5} [0-9]{1,5})\z') { return @{ Exit = 0; Out = $line } }
        return @{ Exit = 0; Out = 'BVCARET none' }
    } catch {
        Log ('CARET failed: ' + $_.Exception.Message)
        return @{ Exit = 1; Out = 'BVCARET unavailable' }
    }
}

# >>> Windows apps (STARTAPPS [<id>], STARTAPP <b64(appid)>)
# The app's 'Windows apps' menu lists the Start menu's apps and launches one in
# the user's desktop. STARTAPPS answers like a RUN, OUT 0 with one line per app,
# <b64(utf8 name)>|<b64(utf8 AppID)> (Get-StartApps, Windows PowerShell 5.1 on
# Windows 10/11), one per AppID, sorted by name, at most BvStartAppsMax apps and
# BvStartAppsMaxBytes bytes, and only IDs STARTAPP takes; a failure answers
# 'BVSTARTAPPS unavailable' with exit 1 (details in the log). STARTAPP hands
# shell:AppsFolder\<AppID> to explorer.exe as one quoted argument, never to
# cmd.exe: the agent's task runs at HighestAvailable, so it is elevated for an
# administrator, and explorer passes the request to the session's running
# shell, so the app starts un-elevated as the shell's child (a packaged app is
# activated by the system either way). It answers 'BVSTARTAPP ok', or with exit
# 1 'BVSTARTAPP refused' (not an AppID) or 'BVSTARTAPP failed'. READY carries
# 'startapps' for both verbs.
$script:BvStartAppsMax = 2000
$script:BvStartAppsMaxBytes = 512KB
# An ID shaped like those Get-StartApps returns: a packaged app's AUMID
# (Microsoft.WindowsCalculator_8wekyb3d8bbwe!App), a registered AppUserModelID
# (Microsoft.Windows.Explorer) or a known folder's {GUID}\relative\path.exe.
# Letters, digits, spaces and ._+-()[]{}~#@!\ only: no quote, control, comma
# (explorer's switch separator), colon, slash, percent or shell metacharacter,
# no '..' or '\\', and no space or backslash at either end.
function Test-BvStartAppId([string]$Id) {
    if ([string]::IsNullOrEmpty($Id) -or $Id.Length -gt 1024) { return $false }
    if ($Id.Contains('..') -or $Id.Contains('\\') -or $Id.StartsWith(' ') -or $Id.EndsWith(' ') -or $Id.StartsWith('\') -or $Id.EndsWith('\')) { return $false }
    return $Id -cmatch '^[\p{L}\p{M}\p{N} ._+()\[\]{}~#@!\\-]+\z'
}
function Get-BvStartApps {
    try {
        $apps = @(Get-StartApps -ErrorAction Stop)
    } catch {
        Log ('STARTAPPS failed: ' + $_.Exception.Message)
        return @{ Exit = 1; Out = 'BVSTARTAPPS unavailable' }
    }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $rows = New-Object 'System.Collections.Generic.List[object]'
    foreach ($app in $apps) {
        $name = ([string]$app.Name).Trim()
        $id = [string]$app.AppID
        if ($name.Length -eq 0 -or $name.Length -gt 256 -or -not (Test-BvStartAppId $id) -or -not $seen.Add($id)) { continue }
        $rows.Add([pscustomobject]@{ Name = $name; AppID = $id })
    }
    $out = New-Object System.Text.StringBuilder
    $count = 0
    foreach ($row in @($rows | Sort-Object Name, AppID)) {
        $line = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($row.Name)) + '|' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($row.AppID))
        if ($count -ge $script:BvStartAppsMax -or $out.Length + 1 + $line.Length -gt $script:BvStartAppsMaxBytes) { break }
        if ($count -gt 0) { [void]$out.Append("`n") }
        [void]$out.Append($line)
        $count++
    }
    Log ('STARTAPPS ' + $count + ' of ' + $apps.Count)
    return @{ Exit = 0; Out = $out.ToString() }
}
function Start-BvStartApp([string]$Arg) {
    $id = $null
    if ($Arg.Length -le 4096 -and $Arg -cmatch '^[A-Za-z0-9+/]+={0,2}\z') {
        try { $id = (New-Object System.Text.UTF8Encoding($false, $true)).GetString([System.Convert]::FromBase64String($Arg)) } catch { $id = $null }
    }
    if (-not (Test-BvStartAppId $id)) {
        Log 'STARTAPP refused'
        return @{ Exit = 1; Out = 'BVSTARTAPP refused' }
    }
    try {
        $explorer = [System.IO.Path]::Combine([Environment]::GetFolderPath('Windows'), 'explorer.exe')
        Start-Process -FilePath $explorer -ArgumentList ('"shell:AppsFolder\' + $id + '"') -ErrorAction Stop
        Log ('STARTAPP ' + $id)
        return @{ Exit = 0; Out = 'BVSTARTAPP ok' }
    } catch {
        Log ('STARTAPP failed: ' + $_.Exception.Message)
        return @{ Exit = 1; Out = 'BVSTARTAPP failed' }
    }
}

function Gle { return [System.Runtime.InteropServices.Marshal]::GetLastWin32Error() }

# CreateFile access rights as EXPLICIT [uint32] decimals. PowerShell 5.1 parses
# the hex literals 0x80000000 / 0xC0000000 as a NEGATIVE [int] (int-min etc.),
# and binding a negative int to the P/Invoke's `uint access` parameter mangles
# the value so CreateFile fails for EVERYTHING (even \\.\C:) with a bogus/stale
# GetLastError. Decimal [uint32] literals avoid the signed-hex trap entirely.
$GENERIC_READ = [uint32]2147483648   # 0x80000000
$GENERIC_RW = [uint32]3221225472     # 0xC0000000 (GENERIC_READ | GENERIC_WRITE)
$FILE_SHARE_RW = [uint32]3           # FILE_SHARE_READ | FILE_SHARE_WRITE
$OPEN_EXISTING = [uint32]3

function Is-BadHandle($handle) {
    if ($null -eq $handle) { return $true }
    $v = $handle.ToInt64()
    return ($v -eq 0) -or ($v -eq -1)
}

# Enumerate present vioser port device-interface paths via cfgmgr32 (returns a
# REG_MULTI_SZ of \\?\... paths; simpler than SetupDi* - no interop structs).
function Get-PortInterfacePaths {
    $result = @()
    $g = $PortGuid
    $size = [uint32]0
    $cr = $K::CM_Get_Device_Interface_List_Size([ref]$size, [ref]$g, [IntPtr]::Zero, 0)
    if ($cr -ne 0) { Log "CM_ListSize cr=$cr"; return $result }
    if ($size -le 1) { Log "CM_ListSize empty size=$size"; return $result }
    $bytes = New-Object byte[] ([int]$size * 2)
    $cr2 = $K::CM_Get_Device_Interface_List([ref]$g, [IntPtr]::Zero, $bytes, $size, 0)
    if ($cr2 -ne 0) { Log "CM_List cr=$cr2"; return $result }
    $joined = [System.Text.Encoding]::Unicode.GetString($bytes)
    foreach ($p in $joined.Split([char]0)) {
        if (-not [string]::IsNullOrWhiteSpace($p)) { $result += $p }
    }
    return $result
}

# Query vioser's VIRTIO_PORT_INFO for an open handle. Returns a hashtable or
# $null. Works right after CreateFile (the ioctl queue is up once the PDO is).
function Get-PortInfoRaw($handle) {
    if (Is-BadHandle $handle) { return $null }
    $buf = New-Object byte[] 256
    $ret = [uint32]0
    $ok = $K::DeviceIoControl($handle, [uint32]$IOCTL_GET_INFORMATION_BUFFERED, [IntPtr]::Zero, 0, $buf, [uint32]$buf.Length, [ref]$ret, [IntPtr]::Zero)
    if (-not $ok -or $ret -lt 7) { return $null }
    $id = [System.BitConverter]::ToUInt32($buf, 0)
    $name = ''
    if ($ret -gt 7) {
        $end = 7
        while ($end -lt $ret -and $buf[$end] -ne 0) { $end++ }
        if ($end -gt 7) { $name = [System.Text.Encoding]::ASCII.GetString($buf, 7, $end - 7) }
    }
    return @{ Id = $id; OutVqFull = $buf[4]; Host = $buf[5]; Guest = $buf[6]; Name = $name }
}

# Idle polls (every ~2 s) log the port state only when it changed, so a
# quiet agent adds no lines; a line each poll was ~43k lines a day.
function Log-PortInfo($handle, [string]$when) {
    $info = Get-PortInfoRaw $handle
    $state = if ($null -eq $info) { 'unavailable' } else { "id=$($info.Id) HostConnected=$($info.Host) GuestConnected=$($info.Guest) OutVqFull=$($info.OutVqFull) name='$($info.Name)'" }
    if ($when -eq 'idle' -and $state -eq $script:LastPortState) { return }
    $script:LastPortState = $state
    Log "PORTINFO[$when] $state"
}

# Discover and open the agent port. Prefer the enumerated device-interface whose
# vioser port Id is 1 (our agent port) or whose Name matches; fall back to the
# name symlinks. Logs every candidate + result so the log reveals the real path.
function Try-OpenPort {
    foreach ($path in @(Get-PortInterfacePaths)) {
        $handle = $K::CreateFile($path, $GENERIC_RW, $FILE_SHARE_RW, [IntPtr]::Zero, $OPEN_EXISTING, 0, [IntPtr]::Zero)
        $gle = Gle
        if (Is-BadHandle $handle) { Log "PORT try iface FAILED gle=$gle ($(Win32Msg $gle)) path=$path"; continue }
        $info = Get-PortInfoRaw $handle
        if ($null -ne $info) {
            Log "PORT try iface OPENED id=$($info.Id) name='$($info.Name)' Host=$($info.Host) path=$path"
            if ($info.Id -eq 1 -or $info.Name -eq 'org.bridgevm.agent.0') {
                Log "PORT PATH FOUND $path"
                return $handle
            }
        } else {
            Log "PORT try iface OPENED (no info) path=$path"
        }
        [void]$K::CloseHandle($handle)
    }
    foreach ($path in @('\\.\Global\org.bridgevm.agent.0', '\\.\org.bridgevm.agent.0')) {
        $handle = $K::CreateFile($path, $GENERIC_RW, $FILE_SHARE_RW, [IntPtr]::Zero, $OPEN_EXISTING, 0, [IntPtr]::Zero)
        $gle = Gle
        if (Is-BadHandle $handle) { Log "PORT try symlink FAILED gle=$gle ($(Win32Msg $gle)) path=$path"; continue }
        Log "PORT PATH FOUND $path"
        return $handle
    }
    return ([System.IntPtr]::Zero)
}

# vioser hands each WriteFile to the device as one transfer. A whole 4 MiB
# clipboard reply (a 5.6 MB line) never left the guest, and hosts before
# 2026-11-07 dropped any write over 64 KiB, a 48 KiB clipboard, so the channel
# waited for that reply forever. Long lines therefore go out in 32 KiB writes;
# the host joins them at the newline.
function Write-Bytes($handle, [byte[]]$data, [string]$what) {
    if (Is-BadHandle $handle) { Log "WriteFile[$what] SKIPPED bad handle"; return }
    $want = $data.Length
    $done = 0
    while ($done -lt $want) {
        $count = [Math]::Min(32768, $want - $done)
        $buf = $data
        if ($done -ne 0 -or $count -ne $want) {
            if ($null -eq $script:BvWriteSlice) { $script:BvWriteSlice = New-Object byte[] 32768 }
            [System.Array]::Copy($data, $done, $script:BvWriteSlice, 0, $count)
            $buf = $script:BvWriteSlice
        }
        $written = [uint32]0
        $ok = $K::WriteFile($handle, $buf, [uint32]$count, [ref]$written, [IntPtr]::Zero)
        $gle = Gle
        if (-not $ok -or $written -eq 0) {
            Log "WriteFile[$what] FAILED ok=$ok written=$written total=$done want=$want gle=$gle"
            return
        }
        # A synchronous WriteFile may complete only a prefix; the loop writes the
        # rest, since a missing newline leaves the host waiting on a partial frame.
        $done += [int]$written
    }
    # Only failures are logged: a line per message (every PONG, clipboard and
    # share poll) grew C:\bvagent.log by about 130k lines a day.
}
function Write-Line($handle, [string]$line, [string]$what) {
    Write-Bytes $handle ([System.Text.Encoding]::ASCII.GetBytes($line + "`n")) $what
}

$script:BvReadBuffer = New-Object byte[] 16384
$script:BvPending = New-Object System.Text.StringBuilder
$script:BvLines = New-Object 'System.Collections.Generic.Queue[string]'
# CLIPGET cache: only re-open the clipboard when the sequence number moved.
# 4294967295 = [uint32]::MaxValue sentinel so the first CLIPGET always reads.
$script:BvClipSeq = [uint32]4294967295
$script:BvClipCache = ''
Log 'Read-Line buffered reader init size=16384'

$script:BvPutStream = $null
$script:BvPutPath = ''
$script:BvPutTotal = [int64]0
$script:BvPutWritten = [int64]0
$script:BvPutSeq = 0

function Get-IoPath([string]$path, [bool]$always = $false) {
    # Win32 refuses a path of 260 characters or more (a folder from 248) unless it starts with
    # \\?\, which .NET 4.6.2 and later accept. \\?\ also skips Win32's name rules (trailing dots
    # and spaces trimmed), which the host's name rules expect, so the path gets them from
    # GetFullPath first. Shorter paths stay as they are.
    if ((-not $always -and $path.Length -lt 248) -or $path.StartsWith('\\?\')) { return $path }
    $full = [System.IO.Path]::GetFullPath($path)
    if ($full -match '^[A-Za-z]:\\') { return '\\?\' + $full }
    if ($full.StartsWith('\\')) { return '\\?\UNC\' + $full.Substring(2) }
    return $path
}

function Set-PutTime([string]$path, [string]$ms) {
    # The Mac file's modification time (ms since 1970) when the host sends one; only the
    # date Explorer shows, so a failure leaves the written file as it is.
    if (-not $ms) { return }
    try { [System.IO.File]::SetLastWriteTimeUtc((Get-IoPath $path), [DateTimeOffset]::FromUnixTimeMilliseconds([long]$ms).UtcDateTime) } catch { }
}

function Close-PutStream {
    if ($null -ne $script:BvPutStream) {
        try { $script:BvPutStream.Close() } catch { }
        $script:BvPutStream = $null
    }
    if ($script:BvPutTemp) { try { [System.IO.File]::Delete($script:BvPutTemp) } catch { } }
    $script:BvPutTemp = ''
    $script:BvPutPath = ''
    $script:BvPutTotal = [int64]0
    $script:BvPutWritten = [int64]0
    $script:BvPutSeq = 0
    $script:BvPutTime = ''
    $script:BvPutSeen = $null
}

# >>> large put
# All PUT paths use New-PutStage and Move-Replace; ordinary and large streams stay independent.
# A large shared-folder file from the Mac (LPUTBEG, LPUTDATA, LPUTEND, LPUTABORT) is written into a
# temporary of its own beside the target, apart from PUTBEG's stream, so clipboard images and tools
# updates can go between its chunks. At the end it is flushed to disk and renamed over the target in
# one step, so the name holds the old file or the whole new one, never part of one. An error or an
# abort deletes the temporary. Its name is exactly .bridgevm-part-<32 lowercase hex>; LSR never lists
# such a file and deletes one no PUT holds once it is a few minutes old (an earlier agent's). Any
# other name, a user's .bridgevm-part-notes too, is a file like any other.
$script:BvLPut = $null

function New-PutStage([string]$path, [bool]$writeThrough = $false) {
    # A file for the shared folder never makes the folder itself: one renamed, moved or deleted in
    # Windows came back holding only that file, and the host took every other file for deleted on
    # the Mac. The host makes a new guest's folder itself, before its first listing.
    $root = $script:BvShareRoot
    foreach ($copy in $script:BvCopyRoots.Values) {
        if ($path.StartsWith($copy, [StringComparison]::OrdinalIgnoreCase)) { $root = $copy; break }
    }
    if ($root -and $path.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) -and -not [System.IO.Directory]::Exists($root)) {
        throw 'The shared folder is missing in Windows.'
    }
    $io = Get-IoPath $path
    $dir = [System.IO.Path]::GetDirectoryName($io)
    if ($dir) { [void][System.IO.Directory]::CreateDirectory($dir) }
    $temp = Get-IoPath ([System.IO.Path]::Combine($dir, '.bridgevm-part-' + [Guid]::NewGuid().ToString('N')))
    $options = if ($writeThrough) { [System.IO.FileOptions]::WriteThrough } else { [System.IO.FileOptions]::None }
    $stream = New-Object System.IO.FileStream($temp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 4096, $options)
    return @{ Stream = $stream; Temp = $temp; Io = $io }
}

function Close-LargePut {
    $put = $script:BvLPut
    $script:BvLPut = $null
    if ($null -eq $put) { return }
    try { $put.Stream.Close() } catch { }
    try { [System.IO.File]::Delete($put.Temp) } catch { }
}

function Get-PutError($err) {
    # A full disk (ERROR_DISK_FULL, ERROR_HANDLE_DISK_FULL) as the one word the host reports.
    $e = $err.Exception
    while ($null -ne $e) {
        if ($e.HResult -eq -2147024784 -or $e.HResult -eq -2147024857) { return 'disk-full' }
        $e = $e.InnerException
    }
    return $err.Exception.Message
}

function Save-WindowsCopy([string]$io, [string[]]$seen, [string]$new) {
    # PUT, PUTBEG and LPUTBEG end with the size and listed time of the Windows file the host last
    # synced at that name, when it knows it (as DEL). A file there that is not that version is a
    # Windows save the Mac has not seen: it is kept as "<stem> (Windows copy)<ext>" before the Mac
    # file takes the name, and the next listing takes it to the Mac. One that holds what $new does is not.
    if ($seen.Count -lt 2) { return }
    $file = New-Object System.IO.FileInfo($io)
    if ($file.Length -eq [int64]$seen[0] -and $file.LastWriteTimeUtc.ToString('o') -ceq $seen[1]) { return }
    if ($file.Length -eq (New-Object System.IO.FileInfo($new)).Length) {
        $sums = foreach ($one in $io, $new) {
            $sha = [System.Security.Cryptography.SHA256]::Create()
            $read = [System.IO.File]::Open($one, 'Open', 'Read', 'ReadWrite, Delete')
            try { [System.BitConverter]::ToString($sha.ComputeHash($read)) } finally { $read.Close(); $sha.Dispose() }
        }
        if ($sums[0] -ceq $sums[1]) { return }
    }
    $name = [System.IO.Path]::GetFileNameWithoutExtension($io)
    $ext = $file.Extension
    # .settings is all extension: an empty stem would name the copy after its folder, outside it.
    if (-not $name) { $name = $file.Name; $ext = '' }
    $stem = [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($io), $name)
    $n = 1
    do {
        $copy = $stem + $(if ($n -eq 1) { ' (Windows copy)' } else { " (Windows copy $n)" }) + $ext
        $n++
    } while ([System.IO.File]::Exists($copy) -or [System.IO.Directory]::Exists($copy))
    [System.IO.File]::Move($io, $copy)
    return $copy
}

# Report only a completed replacement. Keep the original PUTOK line and one serial write.
function Write-PutOK($handle, [string]$path, [long]$count, [string]$copy) {
    $reply = 'PUTOK ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($path)) + ' ' + $count
    if ($copy) {
        try {
            $leaf = [System.IO.Path]::GetFileName($copy)
            $reply = 'SHARECOPY ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($leaf)) + "`n" + $reply
        } catch { } # Optional feedback must not turn a successful PUT into a failure.
    }
    Write-Line $handle $reply 'PUTOK'
}

function Publish-Put([string]$from, [string]$to, [string[]]$seen) {
    # If the name was free or we just freed it, a new Windows save must win
    # the rename. The host can retry and preserve that save on its next PUT.
    $exists = [System.IO.File]::Exists($to)
    $copy = if ($exists) { Save-WindowsCopy $to $seen $from }
    Move-Replace $from $to ($exists -and -not $copy)
    return $copy
}

function Move-Replace([string]$from, [string]$to, [bool]$replace) {
    if ([System.IO.Path]::DirectorySeparatorChar -eq '\' -and (Test-DropReader)) { [BridgeVM.BvDropReader]::Publish($from, $to, $replace); return }
    if ($replace -and [System.IO.File]::Exists($to)) { [System.IO.File]::Replace($from, $to, [NullString]::Value) } else { [System.IO.File]::Move($from, $to) }
}
# <<< large put

# Finder drops land on the logged-on user's Desktop through their own stream, apart from the
# shared folder's PUT stream, so share sync and a drop can take turns on the wire.
$script:BvDropStream = $null
$script:BvDropPath = ''
$script:BvDropTemp = ''
$script:BvDropTotal = [int64]0
$script:BvDropWritten = [int64]0
$script:BvDropSeq = [int64]0

function Close-DropStream([bool]$Keep) {
    if ($null -ne $script:BvDropStream) {
        try { $script:BvDropStream.Close() } catch { }
        $script:BvDropStream = $null
    }
    if (-not $Keep -and $script:BvDropTemp) { try { [System.IO.File]::Delete($script:BvDropTemp) } catch { } }
    $script:BvDropTemp = ''
    $script:BvDropPath = ''
    $script:BvDropTotal = [int64]0
    $script:BvDropWritten = [int64]0
    $script:BvDropSeq = [int64]0
}

# A 1 MiB chunk arrives as about 340 vioser receive buffers (one per ReadFile call). Interpreted,
# that loop is the transfer's ceiling, so the payload line has its own compiled reader. It is
# compiled on the first DROPCAPS, not at agent start, so boot does not pay for it.
$script:BvDropReader = $null
$script:BvDropReaderSource = @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
namespace BridgeVM {
    public static class BvDropReader {
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool ReadFile(IntPtr h, byte[] buf, uint toRead, out uint read, IntPtr overlapped);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool MoveFileEx(string from, string to, uint flags);
        static readonly byte[] Scratch = new byte[65536];

        // Always WRITE_THROUGH, with REPLACE_EXISTING only for a known destination.
        public static void Publish(string from, string to, bool replace) {
            if (!MoveFileEx(from, to, replace ? 9u : 8u)) { throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()); }
        }
        public static long ReadTicks;
        public static long DecodeTicks;

        // Completes one base64 payload line of exactly `want` characters plus its newline, decoding
        // each read as it arrives: Convert.FromBase64String over the whole line was more than half
        // of a chunk's guest time. `prefix` is what the line reader already holds; `rest` returns
        // whatever arrived after the newline. A bad payload is still read to its newline before
        // the error, so the wire stays on a line boundary.
        public static byte[] ReadPayload(IntPtr h, string prefix, int want, int idleMs, out string rest) {
            long start = Stopwatch.GetTimestamp();
            long decode = 0;
            BvDropPayload payload = new BvDropPayload(want);
            byte[] held = Encoding.ASCII.GetBytes(prefix);
            int used = payload.Take(held, 0, held.Length);
            StringBuilder extra = new StringBuilder();
            if (used < prefix.Length) { extra.Append(prefix, used, prefix.Length - used); }
            long idleSince = 0;
            while (!payload.Done) {
                uint read;
                if (!ReadFile(h, Scratch, (uint)Scratch.Length, out read, IntPtr.Zero) || read == 0) {
                    long now = Stopwatch.GetTimestamp();
                    if (idleSince == 0) { idleSince = now; }
                    long idle = now - idleSince;
                    if (idle > idleMs * Stopwatch.Frequency / 1000) { throw new TimeoutException("drop-payload-timeout"); }
                    // Spin for the first few ms: a 1 ms sleep is a 15.6 ms timer tick on Windows.
                    if (idle < Stopwatch.Frequency / 200) { Thread.Sleep(0); } else { Thread.Sleep(1); }
                    continue;
                }
                idleSince = 0;
                long t = Stopwatch.GetTimestamp();
                int take = payload.Take(Scratch, 0, (int)read);
                decode += Stopwatch.GetTimestamp() - t;
                if (take < (int)read) { extra.Append(Encoding.ASCII.GetString(Scratch, take, (int)read - take)); }
            }
            rest = extra.ToString();
            byte[] data = payload.Result();
            DecodeTicks += decode;
            ReadTicks += Stopwatch.GetTimestamp() - start - decode;
            return data;
        }
    }

    // One base64 payload line of `want` characters and its newline, decoded as it arrives, with
    // Convert.FromBase64String's rules: the base64 alphabet only, '=' only as the last one or two
    // characters, and a length that is a multiple of 4.
    public sealed class BvDropPayload {
        static readonly int[] Sextets = BuildSextets();
        readonly int want;
        readonly byte[] data;
        int have, outPos, acc, quad, pad;
        string error;

        static int[] BuildSextets() {
            int[] map = new int[256];
            for (int i = 0; i < 256; i++) { map[i] = -1; }
            string alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
            for (int i = 0; i < 64; i++) { map[alphabet[i]] = i; }
            return map;
        }

        public BvDropPayload(int want) {
            this.want = want;
            data = new byte[want / 4 * 3];
            if (want % 4 != 0) { error = "drop-payload-length"; }
        }

        public bool Done { get { return have == want + 1; } }

        // Takes bytes up to the end of the line; returns how many it took.
        public int Take(byte[] src, int offset, int count) {
            int take = Math.Min(count, want + 1 - have);
            int i = 0;
            while (i < take) {
                // Whole quads ahead of the last one, the only one that can hold padding.
                if (quad == 0 && error == null) {
                    int quads = Math.Min(take - i, want - 4 - have) / 4;
                    for (; quads > 0; quads--) {
                        int p = offset + i;
                        int s0 = Sextets[src[p]], s1 = Sextets[src[p + 1]], s2 = Sextets[src[p + 2]], s3 = Sextets[src[p + 3]];
                        if ((s0 | s1 | s2 | s3) < 0) { break; }
                        int v = (s0 << 18) | (s1 << 12) | (s2 << 6) | s3;
                        data[outPos] = (byte)(v >> 16);
                        data[outPos + 1] = (byte)(v >> 8);
                        data[outPos + 2] = (byte)v;
                        outPos += 3;
                        i += 4;
                        have += 4;
                    }
                    if (i >= take) { break; }
                }
                One(src[offset + i]);
                i++;
            }
            return take;
        }

        void One(int c) {
            int at = have++;
            if (at == want) {
                if (c != '\n' && error == null) { error = "drop-payload-frame"; }
                return;
            }
            if (error != null) { return; }
            int v = Sextets[c];
            if (v < 0) {
                if (c != '=' || at < want - 2) { error = "drop-payload-char"; return; }
                pad++;
                v = 0;
            } else if (pad > 0) {
                error = "drop-payload-char";
                return;
            }
            acc = (acc << 6) | v;
            if (++quad == 4) {
                data[outPos] = (byte)(acc >> 16);
                data[outPos + 1] = (byte)(acc >> 8);
                data[outPos + 2] = (byte)acc;
                outPos += 3;
                quad = 0;
                acc = 0;
            }
        }

        public byte[] Result() {
            if (!Done) { throw new InvalidOperationException("drop-payload-incomplete"); }
            if (error != null) { throw new FormatException(error); }
            if (pad == 0) { return data; }
            byte[] exact = new byte[data.Length - pad];
            Buffer.BlockCopy(data, 0, exact, 0, exact.Length);
            return exact;
        }
    }
}
'@

function Test-DropReader {
    if ($null -eq $script:BvDropReader) {
        try {
            Add-Type -TypeDefinition $script:BvDropReaderSource -ErrorAction Stop
            $script:BvDropReader = $true
        } catch {
            $script:BvDropReader = $false
            Log ('DROP reader unavailable, using Read-Line: ' + $_.Exception.Message)
        }
    }
    return $script:BvDropReader
}

# Chunk replies skip Write-Bytes' per-write log line; a short write still goes through it.
function Write-DropLine($handle, [string]$line) {
    $data = [System.Text.Encoding]::ASCII.GetBytes($line + "`n")
    $written = [uint32]0
    $ok = $K::WriteFile($handle, $data, [uint32]$data.Length, [ref]$written, [IntPtr]::Zero)
    if (-not $ok -or $written -lt $data.Length) {
        $suffix = New-Object byte[] ($data.Length - [int]$written)
        [System.Array]::Copy($data, [int]$written, $suffix, 0, $suffix.Length)
        Write-Bytes $handle $suffix 'DROP'
    }
}

# One path component the host already cleaned for Windows. Anything else is refused, not
# repaired: no separators, invalid or reserved names, '.', '..', or trailing dots and spaces.
function Test-DropName([string]$Name) {
    if ([string]::IsNullOrEmpty($Name) -or $Name -eq '.' -or $Name -eq '..') { return $false }
    if ($Name.IndexOfAny([char[]]'<>:"/\|?*') -ge 0 -or $Name -match '[\x00-\x1F]') { return $false }
    if ($Name.EndsWith('.') -or $Name.EndsWith(' ')) { return $false }
    $stem = $Name.Split('.')[0].TrimEnd(' ')
    return -not ($stem -match '^(CON|PRN|AUX|NUL|COM[0-9\u00B9\u00B2\u00B3]|LPT[0-9\u00B9\u00B2\u00B3])$')
}

# The full path for a dropped item below the Desktop. Every parent must be a real folder, never a
# reparse point; an existing name becomes "name (2).ext" ("name (2)" for a folder). The path is
# returned as is; every file system call on it goes through Get-IoPath, so a dropped folder deeper
# than 260 characters lands too.
# Each dropped file is written to a staging folder and moved to its Desktop name at DROPEND, so a
# drop the agent never finished (a guest restart, the VM stopping) leaves no cut-short file under a
# real name, and a OneDrive Desktop never uploads one. The move must be a rename, so the folder is on
# the target's volume: the user's temp folder when it shares it, else a hidden folder on the Desktop
# itself (a relocated or redirected Desktop). Drops never cross a reparse point below the Desktop.
function Get-DropVolume([string]$Path) {
    if ($Path.StartsWith('\\')) {
        $parts = $Path.Substring(2).Split([char]92)
        if ($parts.Length -ge 2) { return ('\\' + $parts[0] + '\' + $parts[1]).ToUpperInvariant() }
    }
    if ($Path.Length -ge 2) { return $Path.Substring(0, 2).ToUpperInvariant() }
    return $Path
}

function Select-DropStaging([string]$Temp, [string]$Desktop, [string]$Target) {
    if ((Get-DropVolume $Temp) -ceq (Get-DropVolume $Target)) { return [System.IO.Path]::Combine($Temp, 'BridgeVM-drop') }
    return [System.IO.Path]::Combine($Desktop, '.bridgevm-drop')
}

function Get-DropStagingDirs {
    return @([System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'BridgeVM-drop'), [System.IO.Path]::Combine((Get-DropRoot), '.bridgevm-drop'))
}

# A folder the agent made for staging holds this marker; only such a folder is ever cleared, so a
# user's own folder of that name (made by hand, or dropped) keeps its files.
$script:BvDropStagingMarker = '.bridgevm-staging'

function Get-DropStaging([string]$Target) {
    $desktop = Get-DropRoot
    $dir = Select-DropStaging ([System.IO.Path]::GetTempPath()) $desktop $Target
    if (-not [System.IO.Directory]::Exists($dir)) {
        $info = [System.IO.Directory]::CreateDirectory($dir)
        [System.IO.File]::WriteAllBytes([System.IO.Path]::Combine($dir, $script:BvDropStagingMarker), [byte[]]@())
        if ($dir.StartsWith($desktop)) { $info.Attributes = $info.Attributes -bor [System.IO.FileAttributes]::Hidden }
    }
    return $dir
}

# A drop job starts with no file open: anything left here is from an agent that stopped mid-drop.
function Clear-DropStaging {
    foreach ($dir in (Get-DropStagingDirs)) {
        if (-not [System.IO.File]::Exists([System.IO.Path]::Combine($dir, $script:BvDropStagingMarker))) { continue }
        foreach ($file in [System.IO.Directory]::GetFiles($dir)) {
            if ([System.IO.Path]::GetFileName($file) -cmatch '^[0-9a-f]{32}\.part$') { try { [System.IO.File]::Delete($file) } catch { } }
        }
    }
}

# $Leaf in $Dir, or "stem (2).ext" and on when that name is taken.
function Get-FreeDropPath([string]$Dir, [string]$Leaf, [bool]$IsDir) {
    $stem = $Leaf
    $ext = ''
    if (-not $IsDir) {
        $stem = [System.IO.Path]::GetFileNameWithoutExtension($Leaf)
        $ext = [System.IO.Path]::GetExtension($Leaf)
        # .settings is all extension: number it ".settings (2)", not " (2).settings".
        if (-not $stem) { $stem = $Leaf; $ext = '' }
    }
    $target = [System.IO.Path]::Combine($Dir, $Leaf)
    $n = 2
    while ([System.IO.File]::Exists((Get-IoPath $target)) -or [System.IO.Directory]::Exists((Get-IoPath $target))) {
        # NTFS limits each component to 255 UTF-16 units, even with an extended path.
        $suffix = ' ({0})' -f $n
        if ($ext.Length + $suffix.Length -ge 255) { $stem = $Leaf; $ext = '' }
        $cut = 255 - $ext.Length - $suffix.Length
        if ($stem.Length -gt $cut) {
            if ([char]::IsHighSurrogate($stem[$cut - 1])) { $cut-- }
            $stem = $stem.Substring(0, $cut)
        }
        $target = [System.IO.Path]::Combine($Dir, $stem + $suffix + $ext)
        $n++
    }
    return $target
}

function Get-DropRoot {
    $dir = [Environment]::GetFolderPath('Desktop')
    if ([string]::IsNullOrEmpty($dir) -or -not [System.IO.Directory]::Exists($dir)) { throw 'no-desktop' }
    return $dir
}

function Resolve-DropTarget([string]$Root, [string]$Rel, [bool]$IsDir) {
    $dir = $Root
    $parts = $Rel.Split([char]92)
    foreach ($part in $parts) { if (-not (Test-DropName $part)) { throw 'bad-name' } }
    for ($i = 0; $i -lt $parts.Length - 1; $i++) {
        $dir = [System.IO.Path]::Combine($dir, $parts[$i])
        $attr = [System.IO.File]::GetAttributes((Get-IoPath $dir))
        if (($attr -band [System.IO.FileAttributes]::Directory) -eq 0 -or ($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'bad-parent' }
    }
    return Get-FreeDropPath $dir $parts[$parts.Length - 1] $IsDir
}

# >>> open a dropped item (OPENFILE <b64(name)>)
# Finder's Open With > BridgeVM and a drop on the Dock icon copy files like a
# drop on the VM window; then the host asks, for each item the drop put on the
# Desktop, OPENFILE <b64(utf8 name)> -> 'OK OPENFILE', or 'ERR OPENFILE
# refused' (not one name Test-DropName takes, or a reparse point), 'ERR
# OPENFILE missing' or 'ERR OPENFILE failed'. The name is the final one OK
# DROPBEG or OK DROPDIR gave, so the item is directly below Get-DropRoot, the
# Desktop the drop wrote: with no separator, quote or control character it
# cannot name anything else. explorer.exe gets the full path as its one quoted
# argument, never cmd.exe: the agent's task is elevated for an administrator,
# and explorer hands the request to the session's running shell, so the item's
# default app starts un-elevated (as for STARTAPP). READY carries 'openfile'.
function Open-BvDropItem([string]$Arg) {
    $name = $null
    if ($Arg.Length -le 4096 -and $Arg -cmatch '^[A-Za-z0-9+/]+={0,2}\z') {
        try { $name = (New-Object System.Text.UTF8Encoding($false, $true)).GetString([System.Convert]::FromBase64String($Arg)) } catch { $name = $null }
    }
    if (-not (Test-DropName $name)) {
        Log 'OPENFILE refused'
        return 'ERR OPENFILE refused'
    }
    try {
        $path = [System.IO.Path]::Combine((Get-DropRoot), $name)
        $io = Get-IoPath $path
        if (-not ([System.IO.File]::Exists($io) -or [System.IO.Directory]::Exists($io))) {
            Log ('OPENFILE missing ' + $path)
            return 'ERR OPENFILE missing'
        }
        if (([System.IO.File]::GetAttributes($io) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Log ('OPENFILE refused ' + $path)
            return 'ERR OPENFILE refused'
        }
        $explorer = [System.IO.Path]::Combine([Environment]::GetFolderPath('Windows'), 'explorer.exe')
        Start-Process -FilePath $explorer -ArgumentList ('"' + $path + '"') -ErrorAction Stop
        Log ('OPENFILE ' + $path)
        return 'OK OPENFILE'
    } catch {
        Log ('OPENFILE failed: ' + $_.Exception.Message)
        return 'ERR OPENFILE failed'
    }
}

# >>> drop at the point (DROPAT)
# DROPAT <x> <y> <b64(name)>...: once a Finder drop has copied its items to the Desktop, they are dropped
# where the Mac drop was (guest pixels), as a drag from Explorer would: a folder window moves them in, an
# app opens them. The items are the names the drop gave them, checked as for OPENFILE. Over the desktop
# or the taskbar nothing happens, the items are there already. 'OK DROPAT <copy|move|link|none|desktop>',
# where none means the window took nothing; a refused request or a failure answers 'ERR DROPAT <why>'.
# Either way an item the target did not take stays on the Desktop.
$script:BvDropAtSource = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;
namespace BridgeVM {
    // Shown without taking the focus: the agent may not, and the press on it activates it anyway. Kept off
    // the taskbar as a topmost tool window: ShowInTaskbar = false gives a form a hidden owner, and a process's
    // first such form then stayed below the other windows (2026-12-10: 3 of 4 new processes, none of 7 so).
    public class BvDropAtForm : Form {
        protected override bool ShowWithoutActivation { get { return true; } }
        // WS_EX_TOOLWINDOW | WS_EX_TOPMOST
        protected override CreateParams CreateParams {
            get { CreateParams p = base.CreateParams; p.ExStyle |= 0x88; return p; }
        }
    }

    // Windows' drag loop follows real input only: a press on a one-pixel window of ours at the point
    // starts DoDragDrop, and the release there drops onto the window below it. Both are SendInput events;
    // physical pixels throughout (per-monitor aware threads).
    public static class BvDropAt {
        [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
        [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(Point p);
        [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr hWnd, uint flags);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr hWnd, StringBuilder name, int size);
        [DllImport("user32.dll")] static extern uint SendInput(uint count, Input[] inputs, int size);
        [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
        [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int w, int h, uint flags);
        [StructLayout(LayoutKind.Sequential)] public struct Point { public int X, Y; }
        // INPUT with its MOUSEINPUT: the union starts after 8 bytes on 64-bit Windows.
        [StructLayout(LayoutKind.Sequential)] public struct Input {
            public uint Type; public int Pad; public int Dx, Dy; public uint Data, Flags, Time; public IntPtr Extra;
        }
        const uint LeftDown = 0x2, LeftUp = 0x4;
        // The last drop's target window class, and what was at the point when our window never was.
        public static string Note = "";

        static void PerMonitor() {
            try { SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
        }

        // MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE, plus a button.
        static void Mouse(int x, int y, uint button) {
            Input[] input = new Input[1];
            input[0].Dx = (int)(x * 65535L / Math.Max(1, GetSystemMetrics(0) - 1));
            input[0].Dy = (int)(y * 65535L / Math.Max(1, GetSystemMetrics(1) - 1));
            input[0].Flags = 0x8001 | button;
            SendInput(1, input, Marshal.SizeOf(typeof(Input)));
        }

        public static string Drop(int x, int y, string[] paths) {
            string[] result = { "none" };
            Note = "";
            Thread thread = new Thread(delegate() { result[0] = Run(x, y, paths); });
            thread.SetApartmentState(ApartmentState.STA);
            thread.IsBackground = true;
            thread.Start();
            return thread.Join(10000) ? result[0] : "none";
        }

        static string Run(int x, int y, string[] paths) {
            PerMonitor();
            Application.OleRequired();
            Point point; point.X = x; point.Y = y;
            IntPtr root = GetAncestor(WindowFromPoint(point), 2);
            StringBuilder name = new StringBuilder(256);
            if (root == IntPtr.Zero || GetClassName(root, name, name.Capacity) == 0) return "desktop";
            string cls = name.ToString();
            Note = cls;
            if (cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd" || cls == "Shell_SecondaryTrayWnd") return "desktop";
            DragDropEffects effect = DragDropEffects.None;
            bool pressed = false;
            DateTime started = DateTime.UtcNow;
            ManualResetEvent closed = new ManualResetEvent(false);
            Form form = new BvDropAtForm();
            form.FormBorderStyle = FormBorderStyle.None;
            form.TopMost = true;
            form.StartPosition = FormStartPosition.Manual;
            form.Location = new System.Drawing.Point(x, y);
            form.QueryContinueDrag += delegate(object sender, QueryContinueDragEventArgs e) {
                if ((DateTime.UtcNow - started).TotalSeconds > 5) e.Action = DragAction.Cancel;
            };
            form.MouseDown += delegate(object sender, MouseEventArgs e) {
                if (pressed) return;
                pressed = true;
                form.Hide();
                effect = form.DoDragDrop(new DataObject(DataFormats.FileDrop, paths),
                    DragDropEffects.Copy | DragDropEffects.Move | DragDropEffects.Link);
                form.Close();
            };
            IntPtr own = IntPtr.Zero;
            MethodInvoker place = delegate { SetWindowPos(own, new IntPtr(-1), x, y, 1, 1, 0x10); };
            MethodInvoker close = delegate { form.Close(); };
            Thread driver = new Thread(delegate() {
                PerMonitor();
                // Press only on our own window: a press that reached the window below would click it instead.
                bool ours = false;
                for (int i = 0; i < 20 && !ours; i++) {
                    if (closed.WaitOne(50)) return;
                    ours = GetAncestor(WindowFromPoint(point), 2) == own;
                    if (!ours) form.BeginInvoke(place);
                }
                if (!ours) {
                    StringBuilder seen = new StringBuilder(256);
                    GetClassName(GetAncestor(WindowFromPoint(point), 2), seen, seen.Capacity);
                    Note += " saw=" + seen;
                    form.BeginInvoke(close);
                    return;
                }
                Mouse(x, y, LeftDown);
                for (int i = 0; i < 6; i++) { if (closed.WaitOne(60)) return; Mouse(x + 1 - i % 2, y, 0); }
                Mouse(x, y, 0);
                if (closed.WaitOne(120)) return;
                Mouse(x, y, LeftUp);
                // Moves keep the drag loop turning until the target has answered.
                for (int i = 0; i < 60 && !closed.WaitOne(50); i++) Mouse(x + i % 2, y, 0);
            });
            driver.IsBackground = true;
            // A press that never reaches the window ends it after 3 seconds.
            System.Windows.Forms.Timer giveUp = new System.Windows.Forms.Timer();
            giveUp.Interval = 3000;
            giveUp.Tick += delegate { giveUp.Stop(); if (!pressed) form.Close(); };
            form.Shown += delegate {
                // HWND_TOPMOST, SWP_NOACTIVATE: above the focused window even when not activated, and one pixel,
                // below the smallest size a form takes.
                own = form.Handle;
                place();
                giveUp.Start();
                driver.Start();
            };
            try { Application.Run(form); }
            finally { closed.Set(); giveUp.Dispose(); form.Dispose(); }
            if (!pressed) Note += " missed";
            if ((effect & DragDropEffects.Move) != 0) return "move";
            if ((effect & DragDropEffects.Copy) != 0) return "copy";
            if ((effect & DragDropEffects.Link) != 0) return "link";
            return "none";
        }
    }
}
'@
$script:BvDropAtReady = $null
function Initialize-BvDropAt {
    if ($null -eq $script:BvDropAtReady) {
        try {
            Add-Type -TypeDefinition $script:BvDropAtSource -ReferencedAssemblies System.Windows.Forms, System.Drawing -ErrorAction Stop
            $script:BvDropAtReady = $true
        } catch {
            $script:BvDropAtReady = $false
            Log ('DROPAT compile failed: ' + $_.Exception.Message)
        }
    }
    return $script:BvDropAtReady
}
# $Call stands in for the native drop in the contract (tests/integration/agent-drop-at-contract.ps1).
function Invoke-BvDropAt([string]$Arg, [scriptblock]$Call = $null) {
    $parts = $Arg.Split(' ')
    if ($parts.Length -lt 3 -or $parts.Length -gt 1026 -or $parts[0] -cnotmatch '^[0-9]{1,5}\z' -or $parts[1] -cnotmatch '^[0-9]{1,5}\z' -or
        [int]$parts[0] -gt 16384 -or [int]$parts[1] -gt 16384) {
        Log 'DROPAT refused'
        return 'ERR DROPAT refused'
    }
    $paths = New-Object 'System.Collections.Generic.List[string]'
    try { $root = Get-DropRoot } catch { Log ('DROPAT failed: ' + $_.Exception.Message); return 'ERR DROPAT failed' }
    for ($i = 2; $i -lt $parts.Length; $i++) {
        $name = $null
        if ($parts[$i].Length -le 4096 -and $parts[$i] -cmatch '^[A-Za-z0-9+/]+={0,2}\z') {
            try { $name = (New-Object System.Text.UTF8Encoding($false, $true)).GetString([System.Convert]::FromBase64String($parts[$i])) } catch { $name = $null }
        }
        if (-not (Test-DropName $name)) {
            Log 'DROPAT refused'
            return 'ERR DROPAT refused'
        }
        $path = [System.IO.Path]::Combine($root, $name)
        $io = Get-IoPath $path
        if (-not ([System.IO.File]::Exists($io) -or [System.IO.Directory]::Exists($io)) -or
            ([System.IO.File]::GetAttributes($io) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Log ('DROPAT missing ' + $path)
            return 'ERR DROPAT missing'
        }
        [void]$paths.Add($path)
    }
    $native = $null -eq $Call
    if ($native) {
        if (-not (Initialize-BvDropAt)) { return 'ERR DROPAT unavailable' }
        $Call = { param($X, $Y, $Items) [BridgeVM.BvDropAt]::Drop($X, $Y, $Items) }
    }
    try {
        $effect = [string](& $Call ([int]$parts[0]) ([int]$parts[1]) ([string[]]$paths.ToArray()))
        if ($effect -cnotmatch '^(copy|move|link|none|desktop)\z') { $effect = 'none' }
        $note = if ($native) { ' target=' + [BridgeVM.BvDropAt]::Note } else { '' }
        Log ('DROPAT ' + $parts[0] + ' ' + $parts[1] + ' items=' + $paths.Count + ' ' + $effect + $note)
        return 'OK DROPAT ' + $effect
    } catch {
        Log ('DROPAT failed: ' + $_.Exception.Message)
        return 'ERR DROPAT failed'
    }
}

# >>> drag out of Windows (DRAGOUT)
# DRAGOUT: the files of the drag under way in Windows, for the Mac, whose pointer left the display with the button
# held. A small program puts its window below the pointer as the drag's drop target, then ends it there without a drop, so
# the files stay where they are. 'OK DRAGOUT <count> <b64(list)|->' as CLIPXF lists a copy, 0 when no files are
# being dragged; 'ERR DRAGOUT <why>'. DRAGOUT <b64(path)> lists that file instead ("Open on Mac"). The program is compiled once and kept, named by its source.
# It starts after the agent's first answers and stays, hidden: a start takes seconds in a busy Windows, longer than a drag.
$script:BvDragOutProgram = @'
// The drag under way in Windows, taken as its drop target. Its own program because the agent runs elevated, and
// Windows gives no elevated window a drag from an ordinary app: the agent starts it with Explorer's token.
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;
static class DragOut {
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out Point p);
    [DllImport("user32.dll")] static extern uint SendInput(uint count, Input[] inputs, int size);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int w, int h, uint flags);
    [StructLayout(LayoutKind.Sequential)] struct Point { public int X, Y; }
    // INPUT with its MOUSEINPUT: the union starts after 8 bytes on 64-bit Windows.
    [StructLayout(LayoutKind.Sequential)] struct Input {
        public uint Type; public int Pad; public int Dx, Dy; public uint Data, Flags, Time; public IntPtr Extra;
    }
    const uint Moved = 0x1, LeftUp = 0x4;
    const int Side = 48;
    static string answer; // where the answer to request n goes: this path + n
    static void Mouse(int dx, uint flags) {
        Input[] input = new Input[1];
        input[0].Dx = dx;
        input[0].Flags = flags;
        SendInput(1, input, Marshal.SizeOf(typeof(Input)));
    }
    class Target : Form {
        string[] files;
        bool entered, left, released;
        int tick, request;
        Timer timer = new Timer();
        public Target() {
            Text = "BridgeVM drag out";
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.Manual;
            Location = new System.Drawing.Point(-32000, -32000);
            Opacity = 0.01;
            AllowDrop = true;
            timer.Interval = 15;
            timer.Tick += delegate { Step(); };
        }
        protected override bool ShowWithoutActivation { get { return true; } }
        // WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE without WS_EX_APPWINDOW: never listed as an app's window.
        protected override CreateParams CreateParams {
            get { CreateParams p = base.CreateParams; p.ExStyle = (p.ExStyle | 0x08000088) & ~0x40000; return p; }
        }
        protected override void WndProc(ref Message m) {
            if (m.Msg == 0x8000) Take((int)m.WParam); // WM_APP from the agent
            else base.WndProc(ref m);
        }
        void Take(int n) {
            Point at;
            GetCursorPos(out at);
            request = n;
            files = null;
            entered = left = released = false;
            tick = 0;
            // HWND_TOPMOST, SWP_NOACTIVATE; the size is below a form's smallest.
            SetWindowPos(Handle, new IntPtr(-1), at.X - Side / 2, at.Y - Side / 2, Side, Side, 0x10);
            timer.Start();
        }
        protected override void OnDragEnter(DragEventArgs e) {
            entered = true;
            e.Effect = DragDropEffects.None;
            if (e.Data.GetDataPresent(DataFormats.FileDrop)) files = e.Data.GetData(DataFormats.FileDrop) as string[];
        }
        protected override void OnDragLeave(EventArgs e) { left = true; }
        void Step() {
            // Released over a target that takes nothing, the drag ends as if cancelled. A drag without files goes on.
            if (files != null && !left && !released) { released = true; Mouse(0, LeftUp); }
            // The drag loop asks its target again on a move. Moves are counted, not time: a busy Windows is slow at both.
            Mouse(tick++ % 2 == 0 ? 1 : -1, Moved);
            // Once released, the window stays until the drag has left it: moved away earlier, the drop lands in Windows.
            if (!left && (released || (!(entered && files == null) && tick <= 45))) return;
            timer.Stop();
            SetWindowPos(Handle, new IntPtr(-1), -32000, -32000, Side, Side, 0x10);
            // The dragged files' paths, one per line; an empty file when it took none.
            File.WriteAllText(answer + ".new", released ? string.Join("\n", files) : "", new UTF8Encoding(false));
            File.Move(answer + ".new", answer + request);
        }
    }
    [STAThread]
    static void Main(string[] args) {
        try { SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
        answer = args[0];
        Application.Run(new Target());
    }
}
'@
$script:BvDragOutSource = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
namespace BridgeVM {
    public static class BvDragOut {
        [DllImport("user32.dll")] static extern IntPtr GetShellWindow();
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
        [DllImport("user32.dll")] static extern bool GetGUIThreadInfo(uint thread, ref GuiThread info);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr hWnd, StringBuilder name, int size);
        [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr handle, uint ms);
        [DllImport("kernel32.dll")] static extern bool TerminateProcess(IntPtr process, uint code);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true)]
        static extern bool DuplicateTokenEx(IntPtr token, uint access, IntPtr attributes, int level, int type, out IntPtr copy);
        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool CreateProcessWithTokenW(IntPtr token, uint logon, string app, StringBuilder command, uint flags,
            IntPtr environment, string directory, ref Startup startup, out Started started);
        [StructLayout(LayoutKind.Sequential)] struct GuiThread {
            public int Size; public uint Flags; public IntPtr Active, Focus, Capture, Menu, MoveSize, Caret; public int L, T, R, B;
        }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Startup {
            public int Size; public string R1, Desktop, Title; public int X, Y, W, H, Cx, Cy, Fill, Flags;
            public short Show, R2; public IntPtr R3, In, Out, Err;
        }
        [StructLayout(LayoutKind.Sequential)] struct Started { public IntPtr Process, Thread; public int Pid, Tid; }

        [DllImport("user32.dll")] static extern short GetAsyncKeyState(int key);
        public static bool ButtonHeld() { return GetAsyncKeyState(1) < 0; }

        // OLE's drag loop holds the mouse with a hidden window of this class; moving a window or selecting text does not.
        public static bool Dragging() {
            GuiThread info = new GuiThread();
            info.Size = Marshal.SizeOf(typeof(GuiThread));
            StringBuilder name = new StringBuilder(64);
            return GetGUIThreadInfo(0, ref info) && GetClassName(info.Capture, name, name.Capacity) > 0 && name.ToString() == "CLIPBRDWNDCLASS";
        }

        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string title);
        [DllImport("user32.dll")] static extern bool PostMessage(IntPtr window, uint message, IntPtr w, IntPtr l);
        static Started catcher;
        static IntPtr Window() {
            IntPtr window = IntPtr.Zero;
            uint pid;
            do {
                window = FindWindowEx(IntPtr.Zero, window, null, "BridgeVM drag out");
                GetWindowThreadProcessId(window, out pid);
            } while (window != IntPtr.Zero && pid != catcher.Pid);
            return window;
        }
        public static bool Alive() { return catcher.Process != IntPtr.Zero && WaitForSingleObject(catcher.Process, 0) != 0; }
        public static bool Ready() { return Alive() && Window() != IntPtr.Zero; }
        public static void Take(int request) { PostMessage(Window(), 0x8000, new IntPtr(request), IntPtr.Zero); }
        public static void End() { TerminateProcess(catcher.Process, 1); }
        public static bool Explorer() { return GetShellWindow() != IntPtr.Zero; }

        // Runs `command` with Explorer's token and waits for it, or with 0 ms keeps it as the catcher; null, or what failed.
        public static string Run(string command, uint ms) {
            uint pid;
            IntPtr token = IntPtr.Zero, copy = IntPtr.Zero;
            Started started = new Started();
            GetWindowThreadProcessId(GetShellWindow(), out pid);
            IntPtr shell = OpenProcess(0x1000, false, pid);
            try {
                if (!OpenProcessToken(shell, 0x2, out token)) return "token " + Marshal.GetLastWin32Error();
                if (!DuplicateTokenEx(token, 0x18B, IntPtr.Zero, 2, 1, out copy)) return "copy " + Marshal.GetLastWin32Error();
                Startup startup = new Startup();
                startup.Size = Marshal.SizeOf(typeof(Startup));
                if (!CreateProcessWithTokenW(copy, 0, null, new StringBuilder(command), 0x08000000, IntPtr.Zero, null, ref startup, out started))
                    return "start " + Marshal.GetLastWin32Error();
                if (ms == 0) {
                    if (catcher.Process != IntPtr.Zero) CloseHandle(catcher.Process);
                    catcher = started;
                    started.Process = IntPtr.Zero;
                    return null;
                }
                if (WaitForSingleObject(started.Process, ms) == 0) return null;
                TerminateProcess(started.Process, 1);
                return "timeout";
            } finally {
                foreach (IntPtr handle in new IntPtr[] { started.Process, started.Thread, copy, token, shell })
                    if (handle != IntPtr.Zero) CloseHandle(handle);
            }
        }
    }
}
'@
function Initialize-BvLauncher {
    if (-not ('BridgeVM.BvDragOut' -as [type])) { Add-Type -TypeDefinition $script:BvDragOutSource -ErrorAction Stop }
}
function Start-BvProgram([string]$Command, [int]$Milliseconds) { return [BridgeVM.BvDragOut]::Run($Command, $Milliseconds) }
# The path of a small program, compiled once and kept, named by its source.
function Get-BvProgram([string]$Name, [string]$Source, [string[]]$References) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Source))).Replace('-', '').Substring(0, 16)
    $dir = [System.IO.Path]::Combine([Environment]::GetFolderPath('CommonApplicationData'), 'BridgeVM')
    $path = [System.IO.Path]::Combine($dir, $Name + '-' + $hash + '.exe')
    if (-not [System.IO.File]::Exists($path)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
        $made = $path + '.' + $PID + '.exe'
        $more = if ($References) { @{ ReferencedAssemblies = $References } } else { @{} }
        Add-Type -TypeDefinition $Source @more -OutputType WindowsApplication -OutputAssembly $made -ErrorAction Stop
        [System.IO.File]::Move($made, $path)
    }
    return $path
}
$script:BvDragOutAnswer = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'bvdragout-' + $PID + '-')
$script:BvDragOutRequest = 0
$script:BvDragCatcherStarted = $false
function Start-BvDragCatcher {
    Initialize-BvLauncher
    if ([BridgeVM.BvDragOut]::Alive()) { return }
    $script:BvDragCatcherStarted = $true
    $script:BvDragStartTimedOut = $false
    # One an earlier agent left.
    $session = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    Get-Process -Name 'bvdragout-*' -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $session } | Stop-Process -Force
    $program = Get-BvProgram 'bvdragout' $script:BvDragOutProgram @('System.Windows.Forms', 'System.Drawing')
    $failed = Start-BvProgram ('"' + $program + '" "' + $script:BvDragOutAnswer + '"') 0
    if ($failed) { throw $failed }
    Log 'drag catcher started'
}
function Invoke-BvDragOut([string]$Arg = '') {
    $list = $null
    try {
        if ($Arg) {
            $path = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($Arg))
            if ($path -cnotmatch '\A[A-Za-z]:\\[^\x00-\x1f\x7f"<>|?*:]+\z' -or -not [System.IO.File]::Exists((Get-IoPath $path))) { return 'OK DRAGOUT 0 -' }
            return 'OK DRAGOUT ' + (Get-FilesPart @($path) 1)
        }
        Initialize-BvLauncher
        # Explorer can take a moment to begin a drag, its first one most of all. A button let go ends the
        # wait: the next drag is another one.
        $asked = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not [BridgeVM.BvDragOut]::Dragging()) {
            if ($asked.ElapsedMilliseconds -gt 1500 -or -not [BridgeVM.BvDragOut]::ButtonHeld()) { return 'OK DRAGOUT 0 -' }
            Start-Sleep -Milliseconds 25
        }
        $asked.Restart()
        Start-BvDragCatcher
        while (-not [BridgeVM.BvDragOut]::Ready()) {
            if ($asked.ElapsedMilliseconds -gt 10000) {
                # Give a slow start one more drag, then replace the stuck catcher on the next one.
                if ($script:BvDragStartTimedOut) { [BridgeVM.BvDragOut]::End() }
                $script:BvDragStartTimedOut = $true
                throw 'timeout'
            }
            Start-Sleep -Milliseconds 15
        }
        $script:BvDragOutRequest++
        $list = $script:BvDragOutAnswer + $script:BvDragOutRequest
        [BridgeVM.BvDragOut]::Take($script:BvDragOutRequest)
        while (-not [System.IO.File]::Exists($list)) {
            # A catcher with a request must not let go of the button in a later drag.
            if ($asked.ElapsedMilliseconds -gt 10000) { [BridgeVM.BvDragOut]::End(); throw 'timeout' }
            Start-Sleep -Milliseconds 15
        }
        $text = [System.IO.File]::ReadAllText($list)
        $dragged = @(if ($text) { $text.Split("`n") })
        Log ('DRAGOUT items=' + $dragged.Length + ' ms=' + $asked.ElapsedMilliseconds)
        return 'OK DRAGOUT ' + (Get-FilesPart $dragged 4096)
    } catch {
        Log ('DRAGOUT failed: ' + $_.Exception.Message)
        return 'ERR DRAGOUT failed'
    } finally {
        if ($list) { try { [System.IO.File]::Delete($list) } catch { } }
    }
}
# <<< drag out of Windows

# >>> clipboard watch
# CLIPCAPS PUSH: a background thread checks the clipboard sequence number every
# 100 ms. On a change it cancels the main thread's ReadFile on the port, and
# Read-Line writes CLIPCHANGED, so the main thread stays the port's only writer
# and the notice never lands inside a reply. Only that ReadFile can be cancelled:
# inRead covers nothing else, and the lock keeps a cancel from reaching later
# I/O. vioser marks a waiting read cancelable, and a cancelled read takes no
# bytes. Compiled on the first CLIPCAPS PUSH, so boot does not pay for it.
# LINKWATCH (the app's "open Windows links on the Mac") has the same thread watch
# the link file alone, without the clipboard: see "link watch" below. PRINTWATCH has
# it watch the printer's port file: see "print" below.
$script:BvClipPush = $false
$script:BvShareNotice = $null
$script:BvLinkWatch = $false
$script:BvClipWatchReady = $null
$script:BvClipWatchSource = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
namespace BridgeVM {
    // A print job as the print gate sees it (BvClipWatch.PrintGate): its id and JOB_STATUS_* flags.
    public struct BvPrintJob {
        public int Id;
        public int Status;
        public BvPrintJob(int id, int status) { Id = id; Status = status; }
    }

    // The printer's queue for the print gate: winspool here, a model in the contract test.
    public interface IBvPrintQueue {
        // Its jobs in queue order; null when they cannot be read.
        BvPrintJob[] Jobs();
        // Whether the printer is paused; null when that cannot be read.
        bool? Paused();
        bool PausePrinter(bool pause);
        bool PauseJob(int id, bool pause);
        void Close();
    }

    // winspool: the printer opened with administer rights (the agent is an elevated administrator,
    // and Administrators manage printers and documents), opened again after a failure.
    public sealed class BvWinSpool : IBvPrintQueue {
        [StructLayout(LayoutKind.Sequential)]
        struct PrinterDefaults { public IntPtr Datatype; public IntPtr DevMode; public int Access; }
        // JOB_INFO_1W; only JobId and Status are read.
        [StructLayout(LayoutKind.Sequential)]
        struct JobInfo1 {
            public int JobId;
            public IntPtr PrinterName, MachineName, UserName, Document, Datatype, StatusText;
            public int Status, Priority, Position, TotalPages, PagesPrinted;
            public short Year, Month, DayOfWeek, Day, Hour, Minute, Second, Milliseconds;
        }
        [DllImport("winspool.drv", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool OpenPrinter(string name, out IntPtr printer, ref PrinterDefaults defaults);
        [DllImport("winspool.drv", SetLastError = true)]
        static extern bool ClosePrinter(IntPtr printer);
        [DllImport("winspool.drv", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool EnumJobs(IntPtr printer, int first, int count, int level, IntPtr jobs, int size, out int needed, out int returned);
        [DllImport("winspool.drv", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetPrinter(IntPtr printer, int level, IntPtr info, int size, out int needed);
        [DllImport("winspool.drv", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool SetPrinter(IntPtr printer, int level, IntPtr info, int command);
        [DllImport("winspool.drv", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool SetJob(IntPtr printer, int id, int level, IntPtr info, int command);
        const int PrinterAllAccess = 0x000F000C;
        const int InsufficientBuffer = 122;
        readonly string name;
        IntPtr handle = IntPtr.Zero;

        public BvWinSpool(string name) { this.name = name; }

        bool Open() {
            if (handle != IntPtr.Zero) { return true; }
            PrinterDefaults defaults = new PrinterDefaults();
            defaults.Access = PrinterAllAccess;
            IntPtr opened;
            if (!OpenPrinter(name, out opened, ref defaults)) { return false; }
            handle = opened;
            return true;
        }

        public void Close() {
            if (handle != IntPtr.Zero) { ClosePrinter(handle); handle = IntPtr.Zero; }
        }

        public BvPrintJob[] Jobs() {
            if (!Open()) { return null; }
            int needed, returned;
            if (EnumJobs(handle, 0, 256, 1, IntPtr.Zero, 0, out needed, out returned)) { return new BvPrintJob[0]; }
            if (Marshal.GetLastWin32Error() != InsufficientBuffer || needed <= 0) { Close(); return null; }
            IntPtr buffer = Marshal.AllocHGlobal(needed);
            try {
                // More jobs since the first call: this look is skipped.
                if (!EnumJobs(handle, 0, 256, 1, buffer, needed, out needed, out returned)) { return null; }
                int size = Marshal.SizeOf(typeof(JobInfo1));
                BvPrintJob[] jobs = new BvPrintJob[returned];
                for (int i = 0; i < returned; i++) {
                    JobInfo1 info = (JobInfo1)Marshal.PtrToStructure(new IntPtr(buffer.ToInt64() + (long)i * size), typeof(JobInfo1));
                    jobs[i] = new BvPrintJob(info.JobId, info.Status);
                }
                return jobs;
            } finally {
                Marshal.FreeHGlobal(buffer);
            }
        }

        public bool? Paused() {
            if (!Open()) { return null; }
            // PRINTER_INFO_6: the printer's status alone; PRINTER_STATUS_PAUSED is 1. The spooler asks for
            // more than the one DWORD (8 bytes on 64-bit Windows, measured), so the size comes from it.
            int needed;
            GetPrinter(handle, 6, IntPtr.Zero, 0, out needed);
            if (needed < 4 || needed > 4096) { Close(); return null; }
            IntPtr info = Marshal.AllocHGlobal(needed);
            try {
                if (!GetPrinter(handle, 6, info, needed, out needed)) { Close(); return null; }
                return (Marshal.ReadInt32(info) & 1) != 0;
            } finally {
                Marshal.FreeHGlobal(info);
            }
        }

        // PRINTER_CONTROL_PAUSE or PRINTER_CONTROL_RESUME.
        public bool PausePrinter(bool pause) {
            if (!Open()) { return false; }
            if (SetPrinter(handle, 0, IntPtr.Zero, pause ? 1 : 2)) { return true; }
            Close();
            return false;
        }

        // JOB_CONTROL_PAUSE or JOB_CONTROL_RESUME; a job that has just left fails, and that is all.
        public bool PauseJob(int id, bool pause) {
            return Open() && SetJob(handle, id, 0, IntPtr.Zero, pause ? 1 : 2);
        }
    }

    public static class BvClipWatch {
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool ReadFile(IntPtr h, byte[] buf, uint toRead, out uint read, IntPtr overlapped);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool CancelSynchronousIo(IntPtr thread);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern IntPtr OpenThread(uint access, bool inherit, uint id);
        [DllImport("kernel32.dll")]
        static extern uint GetCurrentThreadId();
        [DllImport("kernel32.dll")]
        static extern bool CloseHandle(IntPtr h);
        [DllImport("user32.dll")]
        static extern uint GetClipboardSequenceNumber();
        [StructLayout(LayoutKind.Sequential)]
        struct CursorInfo { public int Size, Flags; public IntPtr Cursor; public int X, Y; }
        [DllImport("user32.dll")]
        static extern bool GetCursorInfo(ref CursorInfo info);
        const uint ThreadTerminate = 0x0001;
        const int OperationAborted = 995;
        static readonly object Gate = new object();
        static IntPtr reader = IntPtr.Zero;
        static uint readerId;
        static bool inRead;
        static bool pending;
        static Thread watcher;
        public static long Notices;
        static volatile bool clip;
        static uint seen;
        // The link file (StartLinks): its size as last seen, the next unread byte, and a wake.
        static volatile string links;
        static long linkSeen;
        static long linkOffset;
        static bool linkPending;
        public const int MaxLinksPerWake = 4;
        // base64 of a 2048-byte URL.
        const int MaxLinkLine = 2732;
        // Print jobs (StartPrint): the printer's port file, the jobs already announced, a wake,
        // and when to look again at a renamed job something still holds open (0: never).
        static volatile string printPort;
        static bool printPending;
        static int printRetry;
        static readonly Dictionary<string, bool> printSent = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
        // The window watch (BvWinWatch) saw a change since the last WINCHANGED.
        static bool winPending, sharePending;
        // Whether Windows shows a pointer, looked at each time this thread wakes for the above: the host cannot see
        // one that Windows draws into the picture itself (too large for the display's hardware pointer, or inverting
        // what is under it). -1: tell the host at the next look.
        static int pointerSeen = -1;
        static bool pointerPending;
        // The contract test substitutes a model.
        public static Func<bool> PointerShows = NativePointerShows;
        // Renamed jobs waiting for the host at most: at this many the printer stays paused, and new
        // jobs wait in its queue.
        public const int MaxPrintJobs = 8;
        // The print gate (PrintGate): the printer's queue, the job let out (0: none), until when the
        // watch looks every 10 ms (a job just let out), and the idle looks.
        static readonly object PrintLock = new object();
        static IBvPrintQueue printQueue;
        static int printReleased;
        static int printFastUntil;
        static int printTicks;
        // The queue of a printer by its name: winspool; the contract test substitutes a model.
        public static Func<string, IBvPrintQueue> OpenPrintQueue = delegate (string printer) { return new BvWinSpool(printer); };
        const int JobPaused = 0x1;
        // JOB_STATUS_DELETING, PRINTING, PRINTED, DELETED, COMPLETE, RETAINED: under way or done.
        const int JobStarted = 0x4 | 0x10 | 0x80 | 0x100 | 0x1000 | 0x2000;

        public static void Start() {
            lock (Gate) {
                if (!clip) { seen = GetClipboardSequenceNumber(); clip = true; }
                StartThread();
            }
        }

        // Watch `path` for appended links. Only read here: the file is the user's.
        public static void StartLinks(string path) {
            lock (Gate) {
                if (links == null) {
                    linkSeen = LinkLength(path);
                    // Lines already there were for an earlier agent: never replayed.
                    linkOffset = Math.Max(linkSeen, 0);
                    links = path;
                }
                StartThread();
            }
        }

        // Watch the printer's port file for finished jobs, the printer paused first: it runs for one
        // job at a time (PrintGate). Jobs renamed beside the port earlier (an earlier agent's, not
        // deleted by the host yet) are announced again. False: the printer could not be paused.
        public static bool StartPrint(string port, string printer) {
            lock (PrintLock) {
                if (printQueue != null) { printQueue.Close(); }
                printQueue = null;
                printReleased = 0;
                IBvPrintQueue queue = OpenPrintQueue(printer);
                if (!Hold(queue)) { queue.Close(); return false; }
                printQueue = queue;
            }
            lock (Gate) {
                printSent.Clear();
                printPort = port;
                printPending = true;
                printRetry = 0;
                StartThread();
            }
            return true;
        }

        public static void StopPrint() {
            lock (Gate) { printPort = null; printPending = false; printRetry = 0; }
            lock (PrintLock) {
                if (printQueue != null) { printQueue.Close(); }
                printQueue = null;
                printReleased = 0;
            }
        }

        // At agent start: a printer left running (an agent that stopped while it had let a job out,
        // then perhaps a reboot) is paused again, so jobs wait in its queue until the watch is back.
        public static bool HoldPrinter(string printer) {
            IBvPrintQueue queue = OpenPrintQueue(printer);
            try { return Hold(queue); } finally { queue.Close(); }
        }

        static bool Hold(IBvPrintQueue queue) {
            bool? paused = queue.Paused();
            return paused == true || (paused == false && queue.PausePrinter(true));
        }

        // A job just let out: the watch looks every 10 ms until it has started, so the printer is
        // paused again long before anything after it could start.
        static bool PrintFast() {
            return printReleased != 0 && unchecked(Environment.TickCount - printFastUntil) < 0;
        }

        static void StartThread() {
            pointerSeen = -1; // a resumed VM's host starts out knowing nothing
            if (watcher != null) { return; }
            watcher = new Thread(Watch);
            watcher.IsBackground = true;
            watcher.Name = "BvClipWatch";
            watcher.Start();
        }

        // False on the secure desktop, for touch (CURSOR_SUPPRESSED) and for an app that set no pointer.
        static bool NativePointerShows() {
            CursorInfo info = new CursorInfo();
            info.Size = Marshal.SizeOf(typeof(CursorInfo));
            return GetCursorInfo(ref info) && info.Flags == 1 && info.Cursor != IntPtr.Zero;
        }

        static void LookAtPointer() {
            int shows = PointerShows() ? 1 : 0;
            lock (Gate) {
                if (shows != pointerSeen) { pointerSeen = shows; pointerPending = true; }
                if (pointerPending && inRead) { CancelSynchronousIo(reader); }
            }
        }

        public static string TakePointer() {
            lock (Gate) { return "POINTER " + Math.Max(pointerSeen, 0); }
        }

        static long LinkLength(string path) {
            FileInfo file = new FileInfo(path);
            return file.Exists ? file.Length : -1;
        }

        static void Watch() {
            while (true) {
                Thread.Sleep(PrintFast() ? 10 : 100);
                // An exception here would end the agent process, not just the watcher.
                try {
                    uint seq = clip ? GetClipboardSequenceNumber() : 0;
                    string path = links;
                    long length = path == null ? 0 : LinkLength(path);
                    string port = printPort;
                    bool claimed = port != null && ClaimPrint(port);
                    if (port != null) { PrintGate(); }
                    lock (Gate) {
                        if (clip && seq != seen) { seen = seq; pending = true; }
                        if (path != null && length != linkSeen) { linkSeen = length; linkPending = true; }
                        bool retry = printRetry != 0 && unchecked(Environment.TickCount - printRetry) >= 0;
                        if (port != null && port == printPort && (claimed || retry)) { printRetry = 0; printPending = true; }
                        if ((pending || linkPending || printPending) && inRead) { CancelSynchronousIo(reader); }
                    }
                    LookAtPointer();
                } catch (Exception) { }
            }
        }

        // Bytes read, 0 when the read failed, -1 when it was cancelled for a
        // clipboard change, -2 for new lines in the link file (TakeLinks), or -3
        // for finished print jobs (TakePrintJobs). -5: TakePointer has news.
        public static int Read(IntPtr h, byte[] buf) {
            lock (Gate) {
                // -4: the windows changed (WindowsChanged) while no read waited; nothing is read.
                if (winPending) { winPending = false; return -4; }
                if (sharePending) { sharePending = false; return -6; }
                uint id = GetCurrentThreadId();
                if (id != readerId || reader == IntPtr.Zero) {
                    if (reader != IntPtr.Zero) { CloseHandle(reader); }
                    reader = OpenThread(ThreadTerminate, false, id);
                    readerId = id;
                }
                inRead = true;
            }
            uint read;
            bool ok = ReadFile(h, buf, (uint)buf.Length, out read, IntPtr.Zero);
            int error = ok ? 0 : Marshal.GetLastWin32Error();
            lock (Gate) {
                inRead = false;
                if (!ok && error == OperationAborted && pending) {
                    pending = false;
                    Notices++;
                    return -1;
                }
                if (!ok && error == OperationAborted && linkPending) {
                    linkPending = false;
                    return -2;
                }
                if (!ok && error == OperationAborted && printPending) {
                    printPending = false;
                    return -3;
                }
                if (!ok && error == OperationAborted && winPending) {
                    winPending = false;
                    return -4;
                }
                if (!ok && error == OperationAborted && sharePending) {
                    sharePending = false;
                    return -6;
                }
                if (!ok && error == OperationAborted && pointerPending) {
                    pointerPending = false;
                    return -5;
                }
            }
            return ok ? (int)read : 0;
        }

        // Up to MaxLinksPerWake new links (base64 of an http(s) URL, as bv-open-url.ps1 appends
        // them, or of file:<path>, bv-open-file.ps1's). The file and its folder are user-writable and this agent is elevated: it opens
        // the file for reading only, never through a reparse point, never deletes or renames it,
        // and passes on only lines that are links, so another file's lines cannot leave the guest.
        public static string[] TakeLinks() {
            List<string> taken = new List<string>();
            string path = links;
            if (path == null) { return taken.ToArray(); }
            try {
                if (!File.Exists(path) ||
                    (File.GetAttributes(Path.GetDirectoryName(path)) & FileAttributes.ReparsePoint) != 0 ||
                    (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0) { return taken.ToArray(); }
                using (FileStream file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                    long length = file.Length;
                    lock (Gate) {
                        // Shorter: the handler started the file again. A backlog this large is no clicks.
                        if (length < linkOffset) { linkOffset = 0; }
                        if (length - linkOffset > 65536) { linkOffset = length; }
                    }
                    byte[] buffer = new byte[(int)Math.Min(length - linkOffset, MaxLinksPerWake * (MaxLinkLine + 2))];
                    file.Seek(linkOffset, SeekOrigin.Begin);
                    int filled = 0;
                    while (filled < buffer.Length) {
                        int n = file.Read(buffer, filled, buffer.Length - filled);
                        if (n <= 0) { break; }
                        filled += n;
                    }
                    int start = 0;
                    for (int i = 0; i < filled && taken.Count < MaxLinksPerWake; i++) {
                        if (buffer[i] != 10) { continue; }
                        string line = Encoding.ASCII.GetString(buffer, start, i - start).TrimEnd((char)13);
                        if (IsLink(line)) { taken.Add(line); }
                        start = i + 1;
                    }
                    // No line end in a full buffer: a line longer than any link, skipped.
                    if (start == 0 && filled == buffer.Length && filled > MaxLinkLine + 2) { start = filled; }
                    lock (Gate) {
                        linkOffset += start;
                        if (start > 0 && linkOffset < length) { linkPending = true; }
                    }
                }
            } catch (Exception) { }
            return taken.ToArray();
        }

        static bool IsLink(string line) {
            if (line.Length == 0 || line.Length > MaxLinkLine || line.Length % 4 != 0 ||
                !Regex.IsMatch(line, @"\A[A-Za-z0-9+/]+={0,2}\z")) { return false; }
            try {
                byte[] bytes = Convert.FromBase64String(line);
                string url = new UTF8Encoding(false, true).GetString(bytes);
                return bytes.Length <= 2048 && (Regex.IsMatch(url, @"\A(?i:https?)://[^\s\x00-\x1f\x7f]+\z") ||
                    Regex.IsMatch(url, @"\Afile:[A-Za-z]:\\[^\x00-\x1f\x7f""<>|?*:]+\z"));
            } catch (Exception) { return false; }
        }

        // A finished job: the spooler's job.pdf renamed to <ticks>.pdf beside it. The spooler
        // holds the file open from the job's start to its end, so the rename fails until then.
        // The folder is the user's and this agent is elevated: never through a reparse point,
        // and only a rename within the folder (never a copy, a write or a delete here).
        static bool ClaimPrint(string port) {
            if (!File.Exists(port)) { return false; }
            string dir = Path.GetDirectoryName(port);
            if ((File.GetAttributes(dir) & FileAttributes.ReparsePoint) != 0 ||
                (File.GetAttributes(port) & FileAttributes.ReparsePoint) != 0) { return false; }
            try {
                File.Move(port, Path.Combine(dir, DateTime.UtcNow.Ticks.ToString("D19") + ".pdf"));
                return true;
            } catch (IOException) {
                return false;
            } catch (UnauthorizedAccessException) {
                return false;
            }
        }

        // The spooler writes every job to the one port file, and a job that starts truncates whatever
        // job.pdf holds. So the printer stays paused, new jobs wait in its queue as spool files (also
        // while no agent runs), and one job at a time is let out: every other job paused, the printer
        // resumed; once it has started, the printer is paused again and the others wait unpaused in
        // the paused queue. The next one goes once the last one has left the queue and its job.pdf
        // was renamed, and only while fewer than MaxPrintJobs renamed jobs wait for the host: at the
        // cap the printer simply stays paused.
        static void PrintGate() {
            lock (PrintLock) {
                IBvPrintQueue queue = printQueue;
                string port = printPort;
                // Idle, twice a second; with a job let out, at every look.
                if (queue == null || port == null || (printReleased == 0 && ++printTicks % 5 != 0)) { return; }
                BvPrintJob[] jobs = queue.Jobs();
                if (jobs == null) { return; }
                bool present = false, started = false;
                foreach (BvPrintJob job in jobs) {
                    if (job.Id == printReleased) { present = true; started = (job.Status & JobStarted) != 0; }
                }
                if (present && !started) {
                    // Not started yet: a job that came in meanwhile waits behind it, paused.
                    foreach (BvPrintJob job in jobs) {
                        if (job.Id != printReleased && (job.Status & JobPaused) == 0) { queue.PauseJob(job.Id, true); }
                    }
                    return;
                }
                printFastUntil = Environment.TickCount;
                // Paused again (or still, or after someone resumed it by hand), so nothing starts after
                // the job let out.
                if (!Hold(queue)) { return; }
                int next = 0;
                if (!present && jobs.Length > 0 && !File.Exists(port) && Renamed(Path.GetDirectoryName(port)) < MaxPrintJobs) {
                    next = jobs[0].Id;
                }
                foreach (BvPrintJob job in jobs) {
                    // Letting one out: the others paused; otherwise all wait unpaused in the paused queue.
                    bool hold = next != 0 && job.Id != next;
                    if (job.Id != printReleased && ((job.Status & JobPaused) != 0) != hold) { queue.PauseJob(job.Id, hold); }
                }
                if (present) { return; }
                printReleased = 0;
                if (next != 0 && queue.PausePrinter(false)) {
                    printReleased = next;
                    printFastUntil = Environment.TickCount + 2000;
                }
            }
        }

        static int Renamed(string dir) {
            int count = 0;
            foreach (string file in Directory.GetFiles(dir, "*.pdf")) {
                if (Regex.IsMatch(Path.GetFileName(file), @"\A[0-9]{19}\.pdf\z")) { count++; }
            }
            return count;
        }

        // The renamed jobs not announced yet, oldest first, as "<b64(utf8 path)> <bytes>": each a
        // regular file that nothing holds open any more, so a job is never announced half-written.
        // One still held (a spooler share mode that allowed the rename) is looked at again in a
        // second. The host fetches each by this path (GETRANGE) and deletes it (DEL).
        public static string[] TakePrintJobs() {
            List<string> jobs = new List<string>();
            string port = printPort;
            if (port == null) { return jobs.ToArray(); }
            bool held = false;
            try {
                string dir = Path.GetDirectoryName(port);
                if ((File.GetAttributes(dir) & FileAttributes.ReparsePoint) != 0) { return jobs.ToArray(); }
                string[] files = Directory.GetFiles(dir, "*.pdf");
                Array.Sort(files, StringComparer.Ordinal);
                foreach (string file in files) {
                    if (!Regex.IsMatch(Path.GetFileName(file), @"\A[0-9]{19}\.pdf\z") || printSent.ContainsKey(file)) { continue; }
                    if ((File.GetAttributes(file) & FileAttributes.ReparsePoint) != 0) { continue; }
                    long length;
                    try {
                        using (FileStream stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.None)) { length = stream.Length; }
                    } catch (IOException) {
                        held = true;
                        continue;
                    }
                    printSent[file] = true;
                    jobs.Add(Convert.ToBase64String(Encoding.UTF8.GetBytes(file)) + " " + length);
                }
            } catch (Exception) { }
            if (held) { lock (Gate) { printRetry = (Environment.TickCount + 1000) | 1; } }
            return jobs.ToArray();
        }

        // From the window watch thread, at most once per BvWinWatch.Interval: Read returns -4 now
        // or at its next call, and Read-Line writes WINCHANGED.
        public static void WindowsChanged() {
            lock (Gate) {
                winPending = true;
                if (inRead) { CancelSynchronousIo(reader); }
            }
        }

        // The two-way share changed since LSR. Wake the port reader without
        // starting the clipboard monitor or reading the clipboard.
        public static void ShareChanged() {
            lock (Gate) {
                sharePending = true;
                if (inRead) { CancelSynchronousIo(reader); }
            }
        }

        public static void ClearWindows() {
            lock (Gate) { winPending = false; }
        }
    }

    // WINWATCH on: window events from every process (SetWinEventHook, out of context) on a thread of
    // its own with a message loop, so no callback runs in PowerShell. A change to a top-level window
    // becomes one BvClipWatch.WindowsChanged, at most one per Interval, and Read-Line writes TakeNotice.
    // WINWATCH off ends the thread and its hooks: nothing watches windows while app windows are off.
    public static class BvWinWatch {
        delegate void WinEventProc(IntPtr hook, uint ev, IntPtr hwnd, int idObject, int idChild, uint thread, uint time);
        [StructLayout(LayoutKind.Sequential)]
        struct Msg { public IntPtr Hwnd; public uint Message; public IntPtr WParam, LParam; public uint Time; public int X, Y; }
        [DllImport("user32.dll")]
        static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr module, WinEventProc proc, uint process, uint thread, uint flags);
        [DllImport("user32.dll")]
        static extern bool UnhookWinEvent(IntPtr hook);
        [DllImport("user32.dll")]
        static extern int GetMessage(out Msg msg, IntPtr hwnd, uint min, uint max);
        [DllImport("user32.dll")]
        static extern IntPtr DispatchMessage(ref Msg msg);
        [DllImport("user32.dll")]
        static extern bool PostThreadMessage(uint thread, uint msg, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll")]
        static extern IntPtr SetTimer(IntPtr hwnd, IntPtr id, uint ms, IntPtr proc);
        [DllImport("user32.dll")]
        static extern bool KillTimer(IntPtr hwnd, IntPtr id);
        [DllImport("user32.dll")]
        static extern bool IsWindow(IntPtr hwnd);
        [DllImport("user32.dll")]
        static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32.dll")]
        static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
        [DllImport("user32.dll")]
        static extern bool IsIconic(IntPtr hwnd);
        [DllImport("user32.dll")]
        static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
        [StructLayout(LayoutKind.Sequential)]
        struct Rect { public int Left, Top, Right, Bottom; }
        [DllImport("user32.dll")]
        static extern bool GetWindowRect(IntPtr hwnd, out Rect bounds);
        [DllImport("user32.dll")]
        static extern int GetWindowRgnBox(IntPtr hwnd, out Rect box);
        [DllImport("dwmapi.dll")]
        static extern int DwmGetWindowAttribute(IntPtr hwnd, uint attribute, out Rect bounds, int size);
        [DllImport("dwmapi.dll")]
        static extern int DwmGetWindowAttribute(IntPtr hwnd, uint attribute, out int value, int size);
        [DllImport("kernel32.dll")]
        static extern uint GetCurrentThreadId();
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern int GetClassNameW(IntPtr hwnd, StringBuilder name, int count);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern int GetWindowTextW(IntPtr hwnd, StringBuilder text, int count);
        // Event ranges: SYSTEM_FOREGROUND; SYSTEM_MINIMIZESTART..END; SYSTEM_DESKTOPSWITCH (UAC's secure desktop, the
        // lock screen); OBJECT_CREATE, DESTROY, SHOW, HIDE; OBJECT_LOCATIONCHANGE, NAMECHANGE; OBJECT_CLOAKED,
        // UNCLOAKED (a Store app shows cloaked first).
        static readonly uint[] Ranges = { 0x0003, 0x0003, 0x0016, 0x0017, 0x0020, 0x0020, 0x8000, 0x8003, 0x800B, 0x800C,
            0x8017, 0x8018 };
        const uint Foreground = 0x0003, DesktopSwitch = 0x0020, Destroy = 0x8001, Hide = 0x8003, LocationChange = 0x800B, NameChange = 0x800C,
            Quit = 0x0012, Timer = 0x0113;
        // One frame at 60 Hz: a window dragged in Windows moves its Mac window as often as Windows moves it (50 ms
        // gave 16 moves a second, seen live).
        public const int Interval = 16;
        // Windows moved or resized since the last notice, the watch thread adds and Read-Line takes them: at
        // most MaxMoves, and whether anything else changed (then the host lists the windows again).
        public const int MaxMoves = 8;
        static readonly object NoticeGate = new object();
        static readonly List<IntPtr> moved = new List<IntPtr>();
        static bool changed;
        // The title last seen per renamed window, at most MaxTitles: Notepad and other editors set their unchanged
        // title again at every keystroke, which changes no row.
        public const int MaxTitles = 256;
        static readonly Dictionary<IntPtr, string> titles = new Dictionary<IntPtr, string>();
        // A window's frame as WINLIST rows give it, {x, y, w, h}, followed by its window rect {x, y, w, h} (outer=)
        // when that was read too; null when it is gone, hidden, minimized or cloaked. The contract test substitutes
        // a model.
        public static Func<IntPtr, int[]> ReadFrame = NativeFrame;
        static readonly object Gate = new object();
        // Kept here for as long as the process lives: the hooks call it.
        static readonly WinEventProc OnEventProc = OnEvent;
        static Thread watcher;
        static volatile uint watcherId;
        static volatile bool hooked;
        // The watch thread's own: a change not yet told, its timer, and when it last told one.
        static bool dirty;
        static IntPtr timer = IntPtr.Zero;
        static int told;

        // True once the hooks are set; idempotent.
        public static bool Start() {
            lock (Gate) {
                if (watcher != null && watcher.IsAlive) { return hooked; }
                BvClipWatch.ClearWindows();
                Clear();
                hooked = false;
                ManualResetEvent ready = new ManualResetEvent(false);
                Thread thread = new Thread(delegate () { Run(ready); });
                thread.IsBackground = true;
                thread.Name = "BvWinWatch";
                thread.Start();
                watcher = thread;
                ready.WaitOne(2000);
                return hooked;
            }
        }

        public static void Stop() {
            lock (Gate) {
                Thread thread = watcher;
                watcher = null;
                if (thread != null && thread.IsAlive) {
                    PostThreadMessage(watcherId, Quit, IntPtr.Zero, IntPtr.Zero);
                    thread.Join(2000);
                }
                BvClipWatch.ClearWindows();
                Clear();
            }
        }

        static void Clear() {
            lock (NoticeGate) { moved.Clear(); changed = false; titles.Clear(); }
        }

        // The windows a list never has (NativeWindowInventory.SkippedClasses, bv-window-inventory.cs, but the taskbar,
        // which the list reads on its own while shown; hidden, it tells nothing): a second display's taskbar, the
        // desktop, tooltips and Windows Terminal's pseudo console windows. Their changes change no row, and they are
        // frequent: tooltips come and go with the pointer. A foreground change still counts.
        static readonly string[] Unlisted = { "Progman", "WorkerW", "Shell_SecondaryTrayWnd",
            "tooltips_class32", "PseudoConsoleWindow" };
        // A window's class name, null when it cannot be read (gone). The contract test substitutes a model.
        public static Func<IntPtr, string> ClassOf = NativeClass;
        // A window's title, null when it cannot be read. The contract test substitutes a model.
        public static Func<IntPtr, string> TitleOf = NativeTitle;

        static string NativeTitle(IntPtr hwnd) {
            StringBuilder text = new StringBuilder(16385); // NativeWindowInventory.MaxTitle and more
            int length = GetWindowTextW(hwnd, text, text.Capacity);
            return length > 0 || IsWindow(hwnd) ? text.ToString() : null;
        }

        static string NativeClass(IntPtr hwnd) {
            StringBuilder name = new StringBuilder(257);
            return GetClassNameW(hwnd, name, name.Capacity) > 0 ? name.ToString() : null;
        }

        // A change to a top-level window: LOCATIONCHANGE moved or resized it, anything else (shown,
        // hidden, gone, foreground, minimized, renamed, cloaked) needs a new list; a rename to the same title is none.
        public static void Note(uint ev, IntPtr hwnd) {
            if (ev != Foreground && ev != DesktopSwitch) {
                string name;
                try { name = ClassOf(hwnd); } catch (Exception) { name = null; }
                if (name != null && Array.IndexOf(Unlisted, name) >= 0) { return; }
            }
            string title = null;
            if (ev == NameChange) {
                try { title = TitleOf(hwnd); } catch (Exception) { title = null; }
            }
            lock (NoticeGate) {
                if (title != null) {
                    string last;
                    if (titles.TryGetValue(hwnd, out last) && last == title) { return; }
                    if (titles.Count >= MaxTitles) { titles.Clear(); }
                    titles[hwnd] = title;
                }
                if (ev != LocationChange) { changed = true; }
                else if (!moved.Contains(hwnd)) {
                    if (moved.Count < MaxMoves) { moved.Add(hwnd); } else { changed = true; }
                }
            }
        }

        // Read-Line's notice for the changes since the last one: "WINCHANGED move=<hwnd>,<x>,<y>,<w>,<h> ..."
        // when windows only moved or resized, each frame read now, so it is no older than a WINLIST reply
        // written before it, and "outer=<hwnd>,<x>,<y>,<w>,<h>" after a move= whose window rect differs (as
        // WINLIST's outer=); a plain "WINCHANGED" when anything else changed or a frame cannot be read;
        // null when an earlier notice already told it all.
        public static string TakeNotice() {
            IntPtr[] windows;
            lock (NoticeGate) {
                bool other = changed;
                windows = moved.ToArray();
                moved.Clear();
                changed = false;
                if (other) { return "WINCHANGED"; }
            }
            if (windows.Length == 0) { return null; }
            StringBuilder line = new StringBuilder("WINCHANGED");
            System.Globalization.CultureInfo invariant = System.Globalization.CultureInfo.InvariantCulture;
            foreach (IntPtr hwnd in windows) {
                int[] frame;
                try { frame = ReadFrame(hwnd); } catch (Exception) { frame = null; }
                if (frame == null || (frame.Length != 4 && frame.Length != 8) || frame[2] <= 0 || frame[3] <= 0) { return "WINCHANGED"; }
                line.Append(" move=").Append(hwnd.ToInt64().ToString(invariant));
                for (int i = 0; i < 4; i++) { line.Append(',').Append(frame[i].ToString(invariant)); }
                if (frame.Length == 8 && frame[6] > 0 && frame[7] > 0 &&
                        (frame[4] != frame[0] || frame[5] != frame[1] || frame[6] != frame[2] || frame[7] != frame[3])) {
                    line.Append(" outer=").Append(hwnd.ToInt64().ToString(invariant));
                    for (int i = 4; i < 8; i++) { line.Append(',').Append(frame[i].ToString(invariant)); }
                }
            }
            return line.ToString();
        }

        // As NativeWindowInventory reads a row (bv-window-inventory.cs): per-monitor aware v2 on this thread,
        // the DWM extended frame bounds, else the window rect, in physical pixels; with the window rect after
        // the frame bounds; narrowed to the window region's box as the row is (Seen).
        static int[] NativeFrame(IntPtr hwnd) {
            if (!IsWindow(hwnd) || !IsWindowVisible(hwnd) || IsIconic(hwnd)) { return null; }
            int cloaked;
            if (DwmGetWindowAttribute(hwnd, 14, out cloaked, 4) == 0 && cloaked != 0) { return null; } // DWMWA_CLOAKED
            IntPtr previous = IntPtr.Zero;
            try { previous = SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
            try {
                Rect bounds, outer;
                bool framed = DwmGetWindowAttribute(hwnd, 9, out bounds, 16) == 0;
                if (!framed && !GetWindowRect(hwnd, out bounds)) { return null; }
                long width = (long)bounds.Right - bounds.Left, height = (long)bounds.Bottom - bounds.Top;
                if (width <= 0 || height <= 0 || width > Int32.MaxValue || height > Int32.MaxValue) { return null; }
                int[] frame = new int[] { bounds.Left, bounds.Top, (int)width, (int)height };
                if (framed && GetWindowRect(hwnd, out outer)) {
                    long outerWidth = (long)outer.Right - outer.Left, outerHeight = (long)outer.Bottom - outer.Top;
                    if (outerWidth > 0 && outerHeight > 0 && outerWidth <= Int32.MaxValue && outerHeight <= Int32.MaxValue) {
                        frame = new int[] { bounds.Left, bounds.Top, (int)width, (int)height,
                            outer.Left, outer.Top, (int)outerWidth, (int)outerHeight };
                    }
                }
                Rect box, window;
                int kind = GetWindowRgnBox(hwnd, out box);
                if ((kind == 2 || kind == 3) && GetWindowRect(hwnd, out window)) {
                    frame = Seen(frame, kind, new int[] { window.Left, window.Top, window.Right, window.Bottom },
                        new int[] { box.Left, box.Top, box.Right, box.Bottom });
                }
                return frame;
            } finally {
                if (previous != IntPtr.Zero) { SetThreadDpiAwarenessContext(previous); }
            }
        }

        // A frame as NativeFrame reads it (left, top, width, height, then the window rect's) narrowed as a list row is
        // (NativeWindowInventory.SeenFrame): a simple or complex window region's box, relative to the window rect
        // (left, top, right, bottom), cuts the frame to the part Windows draws, which then has no outer rect. Anything
        // else leaves the frame. A move= that disagreed with the list put Quick Settings' wallpaper strip back.
        static int[] Seen(int[] frame, int regionKind, int[] window, int[] box) {
            if (regionKind != 2 && regionKind != 3) { return frame; } // SIMPLEREGION, COMPLEXREGION
            int right = frame[0] + frame[2], bottom = frame[1] + frame[3];
            int left = Math.Max(frame[0], window[0] + box[0]), top = Math.Max(frame[1], window[1] + box[1]);
            int seenRight = Math.Min(right, window[0] + box[2]), seenBottom = Math.Min(bottom, window[1] + box[3]);
            if (seenRight <= left || seenBottom <= top) { return frame; }
            if (left == frame[0] && top == frame[1] && seenRight == right && seenBottom == bottom) { return frame; }
            return new int[] { left, top, seenRight - left, seenBottom - top };
        }

        // An exception here would end the agent process, not just the watch.
        static void Run(ManualResetEvent ready) {
            List<IntPtr> hooks = new List<IntPtr>();
            try {
                watcherId = GetCurrentThreadId();
                dirty = false;
                timer = IntPtr.Zero;
                told = Environment.TickCount - Interval;
                for (int i = 0; i < Ranges.Length; i += 2) {
                    // WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS
                    IntPtr hook = SetWinEventHook(Ranges[i], Ranges[i + 1], IntPtr.Zero, OnEventProc, 0, 0, 0x0002);
                    if (hook == IntPtr.Zero) { return; }
                    hooks.Add(hook);
                }
                hooked = true;
                ready.Set();
                Msg msg;
                while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0) {
                    if (msg.Message == Timer && msg.Hwnd == IntPtr.Zero) {
                        KillTimer(IntPtr.Zero, timer);
                        timer = IntPtr.Zero;
                        if (dirty) { Tell(); }
                        continue;
                    }
                    DispatchMessage(ref msg);
                }
            } catch (Exception) {
            } finally {
                hooked = false;
                foreach (IntPtr hook in hooks) { UnhookWinEvent(hook); }
                ready.Set();
            }
        }

        static void Tell() {
            dirty = false;
            told = Environment.TickCount;
            BvClipWatch.WindowsChanged();
        }

        // OBJID_WINDOW and CHILDID_SELF of a visible top-level window, or of one already gone: an
        // out-of-context HIDE or DESTROY may arrive after the window was destroyed. Any foreground change
        // or desktop switch (no window) counts: the list's fg=1, an open shell flyout (Start, Search) and
        // the secure desktop's row follow it, whatever its window looks like. Told at once after a quiet
        // Interval, else when the timer ends it.
        static void OnEvent(IntPtr hook, uint ev, IntPtr hwnd, int idObject, int idChild, uint thread, uint time) {
            try {
                if (ev != Foreground && ev != DesktopSwitch) {
                    if (idObject != 0 || idChild != 0 || hwnd == IntPtr.Zero) { return; }
                    if (IsWindow(hwnd)) {
                        if (GetAncestor(hwnd, 2) != hwnd) { return; } // GA_ROOT: a child window
                        if (ev != Hide && ev != Destroy && !IsWindowVisible(hwnd)) { return; }
                    } else if (ev != Hide && ev != Destroy) { return; }
                }
                Note(ev, hwnd);
                dirty = true;
                if (timer != IntPtr.Zero) { return; }
                int wait = Interval - unchecked(Environment.TickCount - told);
                if (wait > 0) { timer = SetTimer(IntPtr.Zero, IntPtr.Zero, (uint)wait, IntPtr.Zero); }
                if (timer == IntPtr.Zero) { Tell(); }
            } catch (Exception) { }
        }
    }
}
'@
function Initialize-ClipWatch([switch]$ReaderOnly) {
    if ($null -eq $script:BvClipWatchReady) {
        try {
            # LINKWATCH may have compiled it already.
            if (-not ('BridgeVM.BvClipWatch' -as [type])) { Add-Type -TypeDefinition $script:BvClipWatchSource -ErrorAction Stop }
            $script:BvClipWatchReady = $true
        } catch {
            Log ('CLIP WATCH unavailable: ' + $_.Exception.Message)
            $script:BvClipWatchReady = $false
        }
    }
    if ($script:BvClipWatchReady -and -not $ReaderOnly) { [BridgeVM.BvClipWatch]::Start() }
    return $script:BvClipWatchReady
}
# <<< clipboard watch

# >>> link watch
# LINKWATCH: the app turned on "open Windows links on the Mac" and registered the per-user
# BridgeVM browser, whose handler (bv-open-url.ps1, written by the app) appends each link
# as base64 + CRLF to this file. The clipboard watch thread then also checks the file's
# size every 100 ms, with or without CLIPCAPS PUSH, and Read-Line sends OPENURL <b64> for
# each new link between replies. Never started otherwise, so the clipboard path is as before.
function Start-LinkWatch {
    try {
        if (-not ('BridgeVM.BvClipWatch' -as [type])) { Add-Type -TypeDefinition $script:BvClipWatchSource -ErrorAction Stop }
        $dir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'BridgeVM'
        [BridgeVM.BvClipWatch]::StartLinks((Join-Path $dir 'open-links.txt'))
        $script:BvLinkWatch = $true
        return @{ Exit = 0; Out = 'BVLINKS watch=on' }
    } catch {
        Log ('LINK WATCH unavailable: ' + $_.Exception.Message)
        return @{ Exit = 1; Out = 'BVLINKS watch=unavailable' }
    }
}
# <<< link watch

# >>> window watch
# WINWATCH on (the app's app windows mode): BvWinWatch, compiled with the clipboard watch, hooks
# window events on a thread of its own, and Read-Line writes WINCHANGED between replies, at most one
# per 50 ms: with move=<hwnd>,<x>,<y>,<w>,<h> tokens when windows only moved or resized (the host
# moves its windows), each followed by outer=<hwnd>,<x>,<y>,<w>,<h> when its window rect differs, plain
# for anything else (the host lists the windows again). WINWATCH off ends that thread.
$script:BvWinWatch = $false
function Set-BvWinWatch([string]$Arg) {
    try {
        if ($Arg -ceq 'off') {
            if ('BridgeVM.BvWinWatch' -as [type]) { [BridgeVM.BvWinWatch]::Stop() }
            $script:BvWinWatch = $false
            return $true
        }
        if ($Arg -cne 'on') { return $false }
        if (-not ('BridgeVM.BvClipWatch' -as [type])) { Add-Type -TypeDefinition $script:BvClipWatchSource -ErrorAction Stop }
        $script:BvWinWatch = [BridgeVM.BvWinWatch]::Start()
        return $script:BvWinWatch
    } catch {
        Log ('WIN WATCH unavailable: ' + $_.Exception.Message)
        return $false
    }
}
# <<< window watch

# >>> print
# PRINTWATCH: the app's "print to the Mac". The printer 'Mac (BridgeVM)' is the inbox
# Microsoft Print To PDF driver on a Local Port whose name is a file path, so the spooler
# writes each job there as a PDF, with no Save dialog. The spooler opens that file as the
# user who printed, so it lies in this user's own folder. Every job goes to that one file, so
# the printer stays paused and the clipboard watch thread lets one job out at a time
# (BvClipWatch.PrintGate); at agent start a printer left running is paused before anything
# else (Suspend-BvPrinter). The thread renames a finished job.pdf to <ticks>.pdf
# (BvClipWatch.ClaimPrint), and Read-Line writes
# PRINTJOB <b64(path)> <bytes> between replies for each one nothing holds open any more; the
# host fetches it (GETRANGE) and deletes it (DEL). Every step runs only when missing, so a
# later boot changes nothing. PRINTWATCH off stops the watch and removes the printer and its
# port. A failure is one line the app shows once: BVPRINT printer=failed detail=<why>.
$script:BvPrintWatch = $false
$script:BvPrinterName = 'Mac (BridgeVM)'
$script:BvPrintDriver = 'Microsoft Print To PDF'
function Get-BvPrintPort {
    return [System.IO.Path]::Combine([Environment]::GetFolderPath('LocalApplicationData'), 'BridgeVM', 'Print', 'job.pdf')
}
function Install-BvPrinter([string]$Port) {
    if ($null -eq (Get-PrinterDriver -Name $script:BvPrintDriver -ErrorAction SilentlyContinue)) {
        Add-PrinterDriver -Name $script:BvPrintDriver -ErrorAction Stop
    }
    if ($null -eq (Get-PrinterPort -Name $Port -ErrorAction SilentlyContinue)) { Add-PrinterPort -Name $Port -ErrorAction Stop }
    $printer = Get-Printer -Name $script:BvPrinterName -ErrorAction SilentlyContinue
    if ($null -ne $printer -and ($printer.DriverName -cne $script:BvPrintDriver -or $printer.PortName -cne $Port)) {
        Remove-Printer -Name $script:BvPrinterName -ErrorAction Stop
        $printer = $null
    }
    if ($null -eq $printer) { Add-Printer -Name $script:BvPrinterName -DriverName $script:BvPrintDriver -PortName $Port -ErrorAction Stop }
}
# The spooler keeps each local printer under this key: a VM without the printer pays nothing at start.
function Test-BvPrinterExists {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Print\Printers\' + $script:BvPrinterName)
    if ($null -eq $key) { return $false }
    $key.Close()
    return $true
}
function Suspend-BvPrinter {
    try {
        if (-not (Test-BvPrinterExists)) { return }
        if (-not ('BridgeVM.BvClipWatch' -as [type])) { Add-Type -TypeDefinition $script:BvClipWatchSource -ErrorAction Stop }
        if (-not [BridgeVM.BvClipWatch]::HoldPrinter($script:BvPrinterName)) { Log 'PRINT HOLD failed' }
    } catch { Log ('PRINT HOLD unavailable: ' + $_.Exception.Message) }
}
function Start-PrintWatch([string]$Arg) {
    $port = Get-BvPrintPort
    if ($Arg -ceq 'off') {
        if ($script:BvPrintWatch) { [BridgeVM.BvClipWatch]::StopPrint(); $script:BvPrintWatch = $false }
        try {
            $removed = $false
            if ($null -ne (Get-Printer -Name $script:BvPrinterName -ErrorAction SilentlyContinue)) { Remove-Printer -Name $script:BvPrinterName -ErrorAction Stop; $removed = $true }
            if ($null -ne (Get-PrinterPort -Name $port -ErrorAction SilentlyContinue)) { Remove-PrinterPort -Name $port -ErrorAction Stop; $removed = $true }
            if ($removed) { return @{ Exit = 0; Out = 'BVPRINT printer=removed' } }
            return @{ Exit = 0; Out = 'BVPRINT printer=absent' }
        } catch {
            return @{ Exit = 1; Out = 'BVPRINT printer=remove-failed detail=' + (($_.Exception.Message -replace '\s+', ' ').Trim()) }
        }
    }
    try {
        $dir = [System.IO.Path]::GetDirectoryName($port)
        [void][System.IO.Directory]::CreateDirectory($dir)
        if (([System.IO.File]::GetAttributes($dir) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'the print folder is a reparse point' }
        if (-not ('BridgeVM.BvClipWatch' -as [type])) { Add-Type -TypeDefinition $script:BvClipWatchSource -ErrorAction Stop }
        # The gate's printer handle goes first: Install-BvPrinter may make the printer again.
        [BridgeVM.BvClipWatch]::StopPrint()
        $script:BvPrintWatch = $false
        Install-BvPrinter $port
        if (-not [BridgeVM.BvClipWatch]::StartPrint($port, $script:BvPrinterName)) {
            # A printer that cannot be paused would lose jobs (each one truncates job.pdf): it goes.
            Remove-Printer -Name $script:BvPrinterName -ErrorAction SilentlyContinue
            throw 'the printer cannot be paused'
        }
        $script:BvPrintWatch = $true
        return @{ Exit = 0; Out = 'BVPRINT printer=ready' }
    } catch {
        $detail = ($_.Exception.Message -replace '\s+', ' ').Trim()
        Log ('PRINT WATCH unavailable: ' + $detail)
        return @{ Exit = 1; Out = 'BVPRINT printer=failed detail=' + $detail }
    }
}
# <<< print

# >>> share watch
# The host lists the shared folder (LSR) every 2 s. Enumerating it with Get-ChildItem cost the
# guest about 35 us per file each time (8,000 files: 111 ms/s while idle), so LSR re-sends its
# last listing while this watcher saw no change below the root. Events arrive on pool threads;
# the counter is read before each listing, so a change made during one is listed next time.
# A host that names that listing's gen (READY lssame) gets LSSAME instead: at 100,000 files
# the listing is about 13 MB. The listing itself is made by List below, compiled, which lists
# exactly what the Get-ChildItem walk listed (Get-ShareListing).
$script:BvShareWatchSource = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32.SafeHandles;
namespace BridgeVM {
    public static class BvShareWatch {
        static FileSystemWatcher watcher;
        static string root;
        static long changes;
        static volatile bool broken;

        // Watch `path` (anew when it is another root or the watcher failed); false when it cannot.
        public static bool Watch(string path) {
            if (watcher != null && !broken && string.Equals(root, path, StringComparison.OrdinalIgnoreCase)) { return true; }
            if (watcher != null) { watcher.Dispose(); watcher = null; }
            Interlocked.Increment(ref changes);
            if (!Directory.Exists(path)) { return false; }
            FileSystemWatcher next = new FileSystemWatcher(path);
            next.IncludeSubdirectories = true;
            next.NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.Size | NotifyFilters.LastWrite | NotifyFilters.Security;
            next.InternalBufferSize = 65536;
            next.Changed += Bump;
            next.Created += Bump;
            next.Deleted += Bump;
            next.Renamed += Bump;
            // A lost event (buffer overflow) or a dead watcher (root removed): list again, rewatch.
            next.Error += delegate (object sender, ErrorEventArgs e) { broken = true; Changed(); };
            broken = false;
            next.EnableRaisingEvents = true;
            watcher = next;
            root = path;
            return true;
        }

        public static void Forget() { broken = true; }

        // BY_HANDLE_FILE_INFORMATION: its times are FILETIMEs, aligned to 4 bytes.
        [StructLayout(LayoutKind.Sequential, Pack = 4)]
        struct FileInformation {
            public uint Attributes; public long Created, Accessed, Written;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInformation information);

        // The folder itself, whatever its name: volume serial and file ID.
        public static string Id(string path) {
            // No access asked for, all sharing, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS (a folder).
            using (SafeFileHandle folder = CreateFile(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero)) {
                FileInformation information;
                if (folder.IsInvalid || !GetFileInformationByHandle(folder, out information)) { return null; }
                return information.Volume + ":" + information.IndexHigh + ":" + information.IndexLow;
            }
        }

        // One wake per requested listing, even during a whole folder copy.
        public static Action Notice;
        static void Bump(object sender, FileSystemEventArgs e) { Changed(); }
        static void Changed() {
            Interlocked.Increment(ref changes);
            Action notify = Interlocked.Exchange(ref Notice, null);
            if (notify != null) notify();
        }

        public static long Changes { get { return Interlocked.Read(ref changes); } }

        static readonly Regex Part = new Regex("^\\.bridgevm-part-[0-9a-f]{32}$");

        // The rows `relpath|size|isDir|mtimeUtc` below `listRoot` (which ends in a separator) as
        // Get-ChildItem -Recurse -Force under Windows PowerShell 5.1 gives them: in each folder its
        // folders, then its files, each in the order the file system gives them (NTFS: by upcased
        // name), then each folder below in that order. A reparse point (a junction, a link) is
        // listed but not entered. A large PUT's temporary is never listed; one no PUT holds
        // (`held`), five minutes old, is removed. An error in `listRoot` itself fails the listing.
        // A folder below it that cannot be read (access denied, deleted since its parent was read)
        // is listed as not entered, so the host leaves the Mac's copies in it alone and the rest
        // syncs. A folder stack, not recursion, for deep trees.
        public static string List(string listRoot, string held) {
            StringBuilder sb = new StringBuilder();
            Stack<DirectoryInfo> pending = new Stack<DirectoryInfo>();
            pending.Push(new DirectoryInfo(listRoot));
            List<FileSystemInfo> dirs = new List<FileSystemInfo>();
            List<FileSystemInfo> files = new List<FileSystemInfo>();
            while (pending.Count > 0) {
                dirs.Clear();
                files.Clear();
                DirectoryInfo folder = pending.Pop();
                try {
                    foreach (FileSystemInfo e in folder.EnumerateFileSystemInfos()) {
                        if (e is DirectoryInfo) { dirs.Add(e); } else { files.Add(e); }
                    }
                } catch (Exception error) {
                    if (!(error is IOException || error is UnauthorizedAccessException) || folder.FullName.Length <= listRoot.Length) { throw; }
                    Row(sb, listRoot, folder, 1, 1);
                    continue;
                }
                // Directory size is otherwise zero; 1 means listed but not entered.
                // Old hosts ignore directory sizes, so no capability negotiation is needed.
                foreach (FileSystemInfo e in dirs) { Row(sb, listRoot, e, (e.Attributes & FileAttributes.ReparsePoint) != 0 ? 1 : 0, 1); }
                foreach (FileSystemInfo e in files) {
                    if (Part.IsMatch(e.Name)) {
                        bool kept = held != null && Array.Exists(held.Split('|'), delegate(string name) { return string.Equals(name, e.Name, StringComparison.OrdinalIgnoreCase); });
                        if (!kept && e.LastWriteTimeUtc < DateTime.UtcNow.AddMinutes(-5)) { try { e.Delete(); } catch { } }
                        continue;
                    }
                    Row(sb, listRoot, e, ((FileInfo)e).Length, 0);
                }
                for (int i = dirs.Count - 1; i >= 0; i--) {
                    if ((dirs[i].Attributes & FileAttributes.ReparsePoint) == 0) { pending.Push((DirectoryInfo)dirs[i]); }
                }
            }
            return sb.ToString();
        }

        static void Row(StringBuilder sb, string listRoot, FileSystemInfo e, long size, int dir) {
            string full = e.FullName;
            if (!full.StartsWith(listRoot, StringComparison.OrdinalIgnoreCase)) { return; }
            string rel = full.Substring(listRoot.Length);
            if (rel.Length == 0) { return; }
            sb.Append(rel).Append('|').Append(size).Append('|').Append(dir).Append('|').Append(e.LastWriteTimeUtc.ToString("o")).AppendLine();
        }
    }
}
'@
$script:BvShareWatchReady = $null
$script:BvLsrRoot = $null
# The shared folder the host lists (LSR), whether or not it is watched: a PUT never makes it (New-PutStage).
$script:BvShareRoot = $null
$script:BvCopyRoots = @{}
$script:BvLsrChanges = [long]-1
$script:BvLsrAt = [long]0
$script:BvLsrLine = $null
$script:BvLsrGen = $null
# Re-sent for at most this long without a fresh enumeration, whatever the watcher says (a lost
# event or a dead watcher lists afresh at once): a change made through a hard link from outside
# the folder. At 100,000 files a listing costs seconds, so not every minute.
$script:BvLsrMaxAgeTicks = [long](600 * [System.Diagnostics.Stopwatch]::Frequency)

# True while `root` is watched; the listing is then cached between changes.
# >>> share quick access
function Get-ShareShellPath([string]$root) {
    # LSR uses a trailing separator. Explorer, the log and the pin marker use one path.
    $root = [IO.Path]::GetFullPath($root)
    $volumeRoot = [IO.Path]::GetPathRoot($root)
    while ($root.Length -gt $volumeRoot.Length -and ($root.EndsWith('\') -or $root.EndsWith('/'))) {
        $root = $root.Substring(0, $root.Length - 1)
    }
    return $root
}

# Ask the interactive user's shell to open only the folder already listed for sync.
# The request carries no path or shell command. It never creates or pins a folder.
function Open-BvShare([string]$copyNumber) {
    try {
        $root = if ($copyNumber) { $script:BvCopyRoots[$copyNumber] } else { $script:BvShareRoot }
        if (-not [IO.Directory]::Exists($root)) { return @{ Exit = 1; Out = 'BVOPENSHARE missing' } }
        $root = Get-ShareShellPath $root
        if (([IO.File]::GetAttributes($root) -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            return @{ Exit = 1; Out = 'BVOPENSHARE refused' }
        }
        $shell = New-Object -ComObject Shell.Application
        $shell.Open($root)
        return @{ Exit = 0; Out = 'BVOPENSHARE ok' }
    } catch {
        Log ('OPENSHARE failed: ' + $_.Exception.Message)
        return @{ Exit = 1; Out = 'BVOPENSHARE failed' }
    }
}

function Pin-ShareQuickAccess([string]$root) {
    # LSR is only sent while sharing is on. Do not inspect the folder on agent startup.
    if (-not [IO.Directory]::Exists($root)) { return }
    $root = Get-ShareShellPath $root
    # Quick Access is per user, so the marker is too. Older agents kept it in ProgramData\BridgeVM,
    # which the display-driver install locks by moving an unlocked folder aside.
    $marker = Join-Path $env:LOCALAPPDATA 'BridgeVM\share-quick-access.attempted'
    $olderMarker = Join-Path $env:ProgramData 'BridgeVM\share-quick-access.attempted'
    if ([IO.File]::Exists($marker) -or $script:BvSharePinAttempted) { return }
    $script:BvSharePinAttempted = $true
    try {
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($marker))
        # Record the attempt first: never override a later manual unpin, even after a failure.
        [IO.File]::WriteAllText($marker, $root)
        if ([IO.File]::Exists($olderMarker)) { return }
        $shell = New-Object -ComObject Shell.Application
        $folder = $shell.Namespace($root)
        if ($null -eq $folder) { throw 'Shell folder unavailable' }
        $folder.Self.InvokeVerb('pintohome')
        Log ('SHARE Quick Access pin attempted ' + $root)
    } catch { Log ('SHARE Quick Access unavailable: ' + $_.Exception.Message) }
}
# <<< share quick access

# `<root><id>` of the shared folder there now, $null without one (contract tests off Windows: its creation time).
function Get-ShareRootId([string]$root) {
    if (-not [System.IO.Directory]::Exists($root)) { return $null }
    if ($script:BvShareWatchReady -and [System.IO.Path]::DirectorySeparatorChar -eq '\') { return $root + [BridgeVM.BvShareWatch]::Id($root) }
    return $root + [System.IO.Directory]::GetCreationTimeUtc($root).Ticks
}
function Watch-ShareRoot([string]$root) {
    if ($null -eq $script:BvShareWatchReady) {
        try {
            Add-Type -TypeDefinition $script:BvShareWatchSource -ErrorAction Stop
            $script:BvShareWatchReady = $true
        } catch {
            Log ('SHARE WATCH unavailable: ' + $_.Exception.Message)
            $script:BvShareWatchReady = $false
        }
    }
    if (-not $script:BvShareWatchReady) { return $false }
    try { return [BridgeVM.BvShareWatch]::Watch($root) } catch { Log ('SHARE WATCH failed: ' + $_.Exception.Message); return $false }
}

# The LSR rows below `listRoot`: compiled (List above) once the watch helper is in, else the
# Get-ChildItem walk it replaces, which lists the same rows.
function Get-ShareListing([string]$listRoot) {
    $heldNames = @()
    if ($null -ne $script:BvLPut) { $heldNames += [System.IO.Path]::GetFileName($script:BvLPut.Temp) }
    if ($script:BvPutTemp) { $heldNames += [System.IO.Path]::GetFileName($script:BvPutTemp) }
    $heldName = $heldNames -join '|'
    if ($script:BvShareWatchReady) {
        try { return [BridgeVM.BvShareWatch]::List($listRoot, $heldName) } catch [System.Management.Automation.MethodInvocationException] { throw $_.Exception.InnerException }
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($e in Get-ChildItem -LiteralPath $listRoot -Recurse -Force -ErrorAction Stop) {
        # The pattern is written out here: a variable that was ever unset would make
        # -cmatch match every name and leave every file out of the listing.
        if (-not $e.PSIsContainer -and $e.Name -cmatch '^\.bridgevm-part-[0-9a-f]{32}$') {
            # A large PUT's temporary (large put), never listed; an old one no PUT holds is a leftover.
            $held = $heldNames -contains $e.Name
            if (-not $held -and $e.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddMinutes(-5)) { try { $e.Delete() } catch { } }
            continue
        }
        $full = $e.FullName
        if (-not $full.StartsWith($listRoot, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $rel = $full.Substring($listRoot.Length)
        if ([string]::IsNullOrEmpty($rel)) { continue }
        $sz = if ($e.PSIsContainer) { [int](($e.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) } else { $e.Length }
        [void]$sb.AppendLine(('{0}|{1}|{2}|{3}' -f $rel, $sz, [int]$e.PSIsContainer, $e.LastWriteTimeUtc.ToString('o')))
    }
    return $sb.ToString()
}
# <<< share watch

function Read-DataPayload($h, [int]$want) {
    # The payload line after a DROPCHUNK or PUTDATA header, <want> base64 characters: decoded as
    # it arrives (BvDropReader), else read as a line.
    if ($script:BvLines.Count -gt 0) { return , [System.Convert]::FromBase64String($script:BvLines.Dequeue()) }
    if (Test-DropReader) {
        $rest = ''
        $data = [BridgeVM.BvDropReader]::ReadPayload($h, $script:BvPending.ToString(), $want, 30000, [ref]$rest)
        $script:BvPending.Length = 0
        if ($rest.Contains("`n")) {
            $restParts = $rest.Split([char]10)
            for ($i = 0; $i -lt $restParts.Length - 1; $i++) { $script:BvLines.Enqueue($restParts[$i].TrimEnd([char]13)) }
            $rest = $restParts[$restParts.Length - 1]
        }
        [void]$script:BvPending.Append($rest)
        return , $data
    }
    $payload = $null
    for ($i = 0; $null -eq $payload -and $i -lt 15; $i++) { $payload = Read-Line $h }
    return , [System.Convert]::FromBase64String([string]$payload)
}

function Read-Line($handle) {
    # Full line, or $null after ~2s idle so the caller can poll port state.
    if ($script:BvLines.Count -gt 0) { return $script:BvLines.Dequeue() }
    $spins = 0
    while ($true) {
        if (Is-BadHandle $handle) { return $null }
        $read = 0
        if ($script:BvClipPush -or $script:BvLinkWatch -or $script:BvPrintWatch -or $script:BvWinWatch -or $script:BvShareNotice) {
            $read = [BridgeVM.BvClipWatch]::Read($handle, $script:BvReadBuffer)
            if ($read -eq -6) {
                if ($script:BvShareNotice) { Write-Line $handle 'SHARECHANGED' 'SHARECHANGED' }
                continue
            }
            if ($read -eq -4) {
                if ($script:BvWinWatch) {
                    $notice = [BridgeVM.BvWinWatch]::TakeNotice()
                    # A taskbar Explorer showed again while hidden for App Windows (Explorer restarted) is hidden again;
                    # a window shown is a change other than moves (a plain WINCHANGED), so a drag's notices skip this.
                    if ($notice -ceq 'WINCHANGED' -and $null -ne $W -and $W::BarsHidden -and $W::ShellBarShown.Invoke()) {
                        $W::TakeBarSpace(); [void]$W::ShowShellBars($false)
                    }
                    if ($notice) { Write-Line $handle $notice 'WINCHANGED' }
                }
                continue
            }
            if ($read -eq -2) {
                foreach ($link in [BridgeVM.BvClipWatch]::TakeLinks()) { Write-Line $handle ('OPENURL ' + $link) 'OPENURL' }
                continue
            }
            if ($read -eq -3) {
                foreach ($job in [BridgeVM.BvClipWatch]::TakePrintJobs()) { Write-Line $handle ('PRINTJOB ' + $job) 'PRINTJOB' }
                continue
            }
            if ($read -eq -5) { Write-Line $handle ([BridgeVM.BvClipWatch]::TakePointer()) 'POINTER'; continue }
            if ($read -lt 0) { if ($script:BvClipPush) { Write-Line $handle 'CLIPCHANGED' 'CLIPCHANGED' }; continue }
            $ok = $read -gt 0
        } else {
            $ok = $K::ReadFile($handle, $script:BvReadBuffer, [uint32]$script:BvReadBuffer.Length, [ref]$read, [IntPtr]::Zero)
        }
        if (-not $ok -or $read -eq 0) {
            if ($script:BvLines.Count -eq 0) {
                $spins++
                if ($spins -ge 133) { return $null }
            }
            Start-Sleep -Milliseconds 15
            continue
        }
        $spins = 0
        $chunk = [System.Text.Encoding]::ASCII.GetString($script:BvReadBuffer, 0, [int]$read)
        [void]$script:BvPending.Append($chunk)
        if ($chunk.Contains("`n")) {
            $text = $script:BvPending.ToString()
            $parts = $text.Split([char]10)
            $last = $parts.Length - 1
            for ($i = 0; $i -lt $last; $i++) {
                $line = $parts[$i]
                if ($line.EndsWith("`r")) { $line = $line.Substring(0, $line.Length - 1) }
                $script:BvLines.Enqueue($line)
            }
            $script:BvPending.Length = 0
            [void]$script:BvPending.Append($parts[$last])
            if ($script:BvLines.Count -gt 0) { return $script:BvLines.Dequeue() }
        }
    }
}
# A pipe waits for EOF from every inheriting child, even after cmd exits. Use one
# shared output file instead, wait on only the command process, and read a snapshot.
function Initialize-BvCommand {
    if ('BvCommand' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
public static class BvCommand {
    [StructLayout(LayoutKind.Sequential)] struct SA { public int size; public IntPtr descriptor; public int inherit; }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct SI {
        public int size; public string reserved, desktop, title;
        public int x,y,width,height,xchars,ychars,fill,flags;
        public short show,reservedSize; public IntPtr reservedPtr,input,output,error;
    }
    [StructLayout(LayoutKind.Sequential)] struct PI { public IntPtr process,thread; public int pid,tid; }
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)]
    static extern IntPtr CreateFile(string name,uint access,uint share,ref SA sa,uint create,uint flags,IntPtr template);
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)]
    static extern bool CreateProcess(string app,StringBuilder line,IntPtr pa,IntPtr ta,bool inherit,uint flags,IntPtr env,string dir,ref SI si,out PI pi);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr h,uint ms);
    [DllImport("kernel32.dll",SetLastError=true)] static extern bool GetExitCodeProcess(IntPtr h,out int code);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
    public static string Run(string app,string arguments,bool utf8,out int code) {
        string path=Path.GetTempFileName(); IntPtr file=new IntPtr(-1),none=new IntPtr(-1); PI pi=new PI(); code=-1;
        try {
            var sa=new SA { size=Marshal.SizeOf(typeof(SA)),inherit=1 };
            file=CreateFile(path,0x40000000,7,ref sa,2,0x100,IntPtr.Zero);
            if(file==new IntPtr(-1))throw new Win32Exception();
            // Input is NUL, never the agent's hidden console: a command that prompts (del /p, set /p,
            // pause, date) reads end of input and returns instead of waiting forever with the channel.
            none=CreateFile("NUL",0x80000000,3,ref sa,3,0,IntPtr.Zero);
            if(none==new IntPtr(-1))throw new Win32Exception();
            var si=new SI { size=Marshal.SizeOf(typeof(SI)),flags=0x100,input=none,output=file,error=file };
            // CREATE_NO_WINDOW gives the command its own console: its output code page stays its own, and a command
            // that outlives the agent does not keep the agent's conhost, and so its task, running.
            if(!CreateProcess(app,new StringBuilder("\""+app+"\" "+arguments),IntPtr.Zero,IntPtr.Zero,true,0x08000000u,IntPtr.Zero,null,ref si,out pi))throw new Win32Exception();
            if(WaitForSingleObject(pi.process,0xffffffff)!=0)throw new Win32Exception();
            if(!GetExitCodeProcess(pi.process,out code))throw new Win32Exception();
            using(var reader=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.ReadWrite|FileShare.Delete)) {
                long length=reader.Length;
                if(length>16*1024*1024){code=-1;return "command output exceeded 16777216-byte protocol limit";}
                var bytes=new byte[(int)length]; int offset=0;
                while(offset<bytes.Length){int n=reader.Read(bytes,offset,bytes.Length-offset);if(n==0)break;offset+=n;}
                return (utf8 ? Encoding.UTF8 : Console.OutputEncoding).GetString(bytes,0,offset);
            }
        } finally {
            if(pi.thread!=IntPtr.Zero)CloseHandle(pi.thread);
            if(pi.process!=IntPtr.Zero)CloseHandle(pi.process);
            if(file!=new IntPtr(-1))CloseHandle(file);
            if(none!=new IntPtr(-1))CloseHandle(none);
            File.Delete(path);
        }
    }
}
'@
}
function Invoke-B64([string]$b64, [bool]$usePwsh) {
    $cmd = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($b64))
    Initialize-BvCommand
    $utf8 = $false
    $code = 0
    if ($usePwsh) {
        $app = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    } else {
        $app = Join-Path $env:SystemRoot 'System32\cmd.exe'
        # Only vmctl's exact encoded PowerShell request opts into a private UTF-8 console.
        # Never rewrite generic RUN commands, the script body or the command's exit status.
        if ($cmd -cmatch '\Apowershell\.exe -NoProfile -NonInteractive -EncodedCommand ([A-Za-z0-9+/]+={0,2})\z') {
            try {
                $encoded = $Matches[1]
                $scriptText = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encoded))
                $utf8 = $scriptText -cmatch '\A# vmctl [0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\n'
            } catch { $utf8 = $false }
        }
        if ($utf8) {
            # Set only the private console's output code page. chcp also changes input, which
            # can make .NET Framework prepend a BOM to native stdin.
            # Inherit the redirected handles directly; don't pipe the script through PowerShell.
            $app = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $arguments = '-NoProfile -NonInteractive -Command "$ErrorActionPreference=''Stop'';[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false);' +
                '$s=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME ''powershell.exe''),''-NoProfile -NonInteractive -EncodedCommand ' + $encoded + ''');' +
                '$s.UseShellExecute=$false;$p=[Diagnostics.Process]::Start($s);$p.WaitForExit();exit $p.ExitCode"'
        }
        else { $arguments = '/c "' + $cmd + '"' }
    }
    $out = [BvCommand]::Run($app, $arguments, $utf8, [ref]$code)
    return @{ Exit = $code; Out = $out }
}

function Write-CommandResult($handle, $result) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$result.Out)
    $chunk = 24576
    $max = 16 * 1024 * 1024
    if ($bytes.Length -gt $max) {
        $message = [System.Text.Encoding]::UTF8.GetBytes("command output exceeded ${max}-byte protocol limit")
        Write-Line $handle ("OUT -1 " + [System.Convert]::ToBase64String($message)) 'OUT-LIMIT'
        return
    }
    if ($bytes.Length -le $chunk) {
        Write-Line $handle ("OUT " + $result.Exit + " " + [System.Convert]::ToBase64String($bytes)) 'OUT'
        return
    }

    # Large shell output must not be one unbounded protocol line. The same
    # 24-KiB raw chunk size used by GET keeps every base64 frame near 32 KiB.
    $n = [int][System.Math]::Ceiling($bytes.Length / [double]$chunk)
    Write-Line $handle ("OUTBEG " + $result.Exit + " " + $bytes.Length + " " + $n) 'OUTBEG'
    $seq = 0
    $off = 0
    while ($off -lt $bytes.Length) {
        $len = [System.Math]::Min($chunk, $bytes.Length - $off)
        $slice = New-Object byte[] $len
        [System.Array]::Copy($bytes, $off, $slice, 0, $len)
        Write-Line $handle ("OUTCHUNK " + $seq + " " + [System.Convert]::ToBase64String($slice)) 'OUTCHUNK'
        $off += $len
        $seq++
    }
    Write-Line $handle ("OUTEND " + $seq) 'OUTEND'
}

# >>> clipboard images (CLIPCAPS, CLIPX, CLIPSETIMG)
# PNG bytes move as files in $script:BvClipDir through PUTBEG/PUTCHUNK/PUTEND
# and GET, never in a command line. BridgeVM.BvClipImage reads and sets the
# clipboard on its own STA thread: Windows Forms needs STA, and a wedged
# clipboard call must not hold this loop. It is compiled on the first CLIPCAPS;
# when that fails the agent answers a bare CLIPCAPS and the host keeps text only.
# CLIPSET writes the text from a short-lived STA thread. The thread that sets the
# clipboard becomes its owner, and a later copy in any guest app first waits for the
# owner to answer. This agent's thread sits in ReadFile without pumping messages, so
# each such copy stalled about 5 s (the hung-window timeout). A thread that has
# exited owns nothing. Each such thread ends with Application.ExitThread(): WinForms
# keeps a context with a duplicate of the thread's handle for every thread that touched
# the clipboard until the thread disposes it, so without it each call kept one handle
# (a 2-hour soak: 1,048 thread handles).
$script:BvClipTextSource = @'
using System;
using System.Threading;
using System.Windows.Forms;
namespace BridgeVM {
    public static class BvClipText {
        public static void Set(string text) {
            Exception failure = null;
            Thread thread = new Thread(delegate () {
                try {
                    if (string.IsNullOrEmpty(text)) { Clipboard.Clear(); }
                    else { Clipboard.SetDataObject(new DataObject(DataFormats.UnicodeText, text), true, 10, 100); }
                } catch (Exception e) { failure = e; } finally { Application.ExitThread(); }
            });
            thread.TrySetApartmentState(ApartmentState.STA);
            thread.IsBackground = true;
            thread.Start();
            if (!thread.Join(20000)) { throw new TimeoutException("the clipboard did not answer"); }
            if (failure != null) { throw new InvalidOperationException(failure.Message, failure); }
        }

        // The poll verbs' text read, on its own STA thread like Set: Get-Clipboard ran on the
        // agent's only thread with no time limit, so one wedged read held every agent feature.
        public static string Get() {
            string text = null;
            Exception failure = null;
            Thread thread = new Thread(delegate () {
                try { text = Clipboard.GetText(TextDataFormat.UnicodeText); }
                catch (Exception e) { failure = e; } finally { Application.ExitThread(); }
            });
            thread.TrySetApartmentState(ApartmentState.STA);
            thread.IsBackground = true;
            thread.Start();
            if (!thread.Join(20000)) { throw new TimeoutException("the clipboard did not answer"); }
            if (failure != null) { throw new InvalidOperationException(failure.Message, failure); }
            return text ?? "";
        }
    }
}
'@

# Without the helper (it failed to compile), Set-Clipboard and Get-Clipboard as before.
function Initialize-ClipText {
    if ($null -eq $script:BvClipTextReady) {
        try {
            Add-Type -TypeDefinition $script:BvClipTextSource -ReferencedAssemblies System.Windows.Forms -ErrorAction Stop
            $script:BvClipTextReady = $true
        } catch {
            Log ('CLIP TEXT helper unavailable, using Set-Clipboard and Get-Clipboard: ' + $_.Exception.Message)
            $script:BvClipTextReady = $false
        }
    }
    return $script:BvClipTextReady
}

function Set-ClipText([string]$text) {
    if (Initialize-ClipText) { [BridgeVM.BvClipText]::Set($text) } else { Set-Clipboard -Value $text -ErrorAction Stop }
}

# The text CLIPGET, CLIPX, CLIPXH and CLIPXF send. The host polls every second, and
# repeatedly opening the OLE clipboard from PS 5.1 wedges after a few hundred calls
# (live-observed: the agent froze inside Get-Clipboard ~5-6 min into every clipsync run,
# killing the channel). So the read is gated behind user32's GetClipboardSequenceNumber -
# a cheap, never-blocking query that bumps on every clipboard change - and a cached copy
# is served while the sequence is unchanged (idle polls open the clipboard zero times).
# A read that fails or times out keeps the last text, and is tried again (Test-ClipRetry).
function Update-ClipTextCache {
    $seq = $K::GetClipboardSequenceNumber()
    if ($seq -eq $script:BvClipSeq) { return }
    try {
        if (Initialize-ClipText) { $script:BvClipCache = [BridgeVM.BvClipText]::Get() }
        else { $c = Get-Clipboard -Raw -ErrorAction SilentlyContinue; $script:BvClipCache = if ($null -ne $c) { [string]$c } else { '' } }
        $script:BvClipSeq = $seq
    } catch {
        Log ('CLIP TEXT read failed, keeping the last text: ' + $_.Exception.Message)
        if (-not (Test-ClipRetry 'text' $seq)) { $script:BvClipSeq = $seq }
    }
}

# A clipboard part whose read failed (another app holding the clipboard, as clipboard history and
# Office do right after a copy) is read again at the next poll, at most three times for one change;
# after that the change keeps what the failed read gave. True while a retry is left.
$script:BvClipRetries = @{}
function Test-ClipRetry([string]$part, [uint32]$seq) {
    $last = $script:BvClipRetries[$part]
    $count = if ($null -ne $last -and $last[0] -eq $seq) { $last[1] + 1 } else { 1 }
    $script:BvClipRetries[$part] = @($seq, $count)
    return $count -lt 3
}

$script:BvClipImageSource = @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Windows.Forms;
namespace BridgeVM {
    public static class BvClipImage {
        public const int MaxBytes = 134217728;
        public const int MaxSide = 16384;
        public const int HtmlMaxBytes = 4194304;
        public const int FilesMax = 4096;

        [DllImport("user32.dll", SetLastError = true)] static extern bool OpenClipboard(IntPtr owner);
        [DllImport("user32.dll")] static extern bool CloseClipboard();
        [DllImport("user32.dll")] static extern IntPtr GetClipboardData(uint format);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern uint RegisterClipboardFormat(string name);
        [DllImport("kernel32.dll")] static extern IntPtr GlobalLock(IntPtr memory);
        [DllImport("kernel32.dll")] static extern bool GlobalUnlock(IntPtr memory);
        [DllImport("kernel32.dll")] static extern UIntPtr GlobalSize(IntPtr memory);

        static void OnSta(ThreadStart body) {
            Exception failure = null;
            Thread thread = new Thread(delegate () {
                // ExitThread releases the thread's WinForms context (see BvClipTextSource).
                try { body(); } catch (Exception e) { failure = e; } finally { Application.ExitThread(); }
            });
            // Always succeeds on Windows before Start; Clipboard refuses a non-STA thread anyway.
            thread.TrySetApartmentState(ApartmentState.STA);
            thread.IsBackground = true;
            thread.Start();
            if (!thread.Join(20000)) { throw new TimeoutException("the clipboard did not answer"); }
            if (failure != null) { throw new InvalidOperationException(failure.Message, failure); }
        }

        // Width and height from a PNG's signature and IHDR; false when it is no PNG.
        public static bool PngSize(byte[] png, out int width, out int height) {
            width = 0;
            height = 0;
            byte[] head = new byte[] { 137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82 };
            if (png == null || png.Length < 33) { return false; }
            for (int i = 0; i < head.Length; i++) { if (png[i] != head[i]) { return false; } }
            long w = ((long)png[16] << 24) | ((long)png[17] << 16) | ((long)png[18] << 8) | png[19];
            long h = ((long)png[20] << 24) | ((long)png[21] << 16) | ((long)png[22] << 8) | png[23];
            if (w < 1 || h < 1 || w > int.MaxValue || h > int.MaxValue) { return false; }
            width = (int)w;
            height = (int)h;
            return true;
        }

        public static string Sha256Hex(byte[] bytes) {
            using (SHA256 sha = SHA256.Create()) {
                StringBuilder hex = new StringBuilder(64);
                foreach (byte b in sha.ComputeHash(bytes)) { hex.Append(b.ToString("x2")); }
                return hex.ToString();
            }
        }

        // One clipboard write of the text (when not empty) and the PNG: a bitmap for
        // Paint and Word, and the PNG bytes as the registered "PNG" format, which keeps
        // transparency and reads back unchanged. Returns "<width> <height>".
        public static string Set(byte[] png, string text) {
            int width, height;
            if (png == null || png.Length > MaxBytes || !PngSize(png, out width, out height) || width > MaxSide || height > MaxSide) {
                throw new InvalidDataException("not a PNG within the clipboard image limits");
            }
            OnSta(delegate () {
                using (MemoryStream source = new MemoryStream(png))
                using (Bitmap bitmap = new Bitmap(source)) {
                    DataObject data = new DataObject();
                    if (!string.IsNullOrEmpty(text)) { data.SetData(DataFormats.UnicodeText, true, text); }
                    data.SetData(DataFormats.Bitmap, true, bitmap);
                    data.SetData("PNG", false, new MemoryStream(png));
                    Clipboard.SetDataObject(data, true, 10, 100);
                }
            });
            return width + " " + height;
        }

        // The clipboard image as PNG: the "PNG" format's own bytes when they are a PNG,
        // else the bitmap encoded as PNG. Null without an image; an image over MaxSide
        // returns null with its size set.
        public static byte[] Get(out int width, out int height) {
            byte[] result = null;
            int w = 0, h = 0;
            OnSta(delegate () {
                IDataObject data = Clipboard.GetDataObject();
                if (data == null) { return; }
                if (data.GetDataPresent("PNG", false)) {
                    MemoryStream stream = data.GetData("PNG", false) as MemoryStream;
                    int pw, ph;
                    if (stream != null) {
                        byte[] bytes = stream.ToArray();
                        if (PngSize(bytes, out pw, out ph)) { result = bytes; w = pw; h = ph; return; }
                    }
                }
                if (!data.GetDataPresent(DataFormats.Bitmap, true)) { return; }
                // Copied cells: Excel and LibreOffice offer a picture of them too, and the Mac
                // app would paste that instead of the table their text and HTML make.
                if (data.GetDataPresent("Biff12", false) || data.GetDataPresent("Biff8", false)) { return; }
                using (Image image = data.GetData(DataFormats.Bitmap, true) as Image) {
                    if (image == null) { return; }
                    w = image.Width;
                    h = image.Height;
                    if (w > MaxSide || h > MaxSide) { return; }
                    using (MemoryStream output = new MemoryStream()) {
                        image.Save(output, ImageFormat.Png);
                        result = output.ToArray();
                    }
                }
            });
            width = w;
            height = h;
            return result;
        }

        // One clipboard write of the text (when not empty) and the exact "HTML Format"
        // bytes, NUL-terminated as browsers write them. Windows Forms' own HTML path
        // would encode the string as ANSI; the format is UTF-8.
        public static void SetHtml(string text, byte[] html) {
            if (html == null || html.Length == 0 || html.Length > HtmlMaxBytes) {
                throw new InvalidDataException("no HTML within the clipboard limit");
            }
            byte[] terminated = new byte[html.Length + 1];
            Buffer.BlockCopy(html, 0, terminated, 0, html.Length);
            OnSta(delegate () {
                DataObject data = new DataObject();
                if (!string.IsNullOrEmpty(text)) { data.SetData(DataFormats.UnicodeText, true, text); }
                data.SetData("HTML Format", false, new MemoryStream(terminated));
                Clipboard.SetDataObject(data, true, 10, 100);
            });
        }

        // The clipboard's "HTML Format" bytes up to the first NUL, read raw (Windows
        // Forms would decode them as ANSI). Null without HTML, or over HtmlMaxBytes
        // with size set.
        public static byte[] GetHtml(out int size) {
            byte[] result = null;
            int n = 0;
            OnSta(delegate () {
                uint format = RegisterClipboardFormat("HTML Format");
                bool open = false;
                for (int i = 0; i < 10 && !(open = OpenClipboard(IntPtr.Zero)); i++) { Thread.Sleep(20); }
                if (!open) { throw new IOException("the clipboard is busy"); }
                try {
                    IntPtr memory = GetClipboardData(format);
                    if (memory == IntPtr.Zero) { return; }
                    IntPtr p = GlobalLock(memory);
                    if (p == IntPtr.Zero) { return; }
                    try {
                        long total = (long)GlobalSize(memory).ToUInt64();
                        byte[] bytes = new byte[(int)Math.Min(total, (long)HtmlMaxBytes + 1)];
                        Marshal.Copy(p, bytes, 0, bytes.Length);
                        int end = Array.IndexOf(bytes, (byte)0);
                        if (end < 0) { end = bytes.Length; }
                        if (end > HtmlMaxBytes) { n = (int)Math.Min(total, int.MaxValue); return; }
                        if (end == 0) { return; }
                        n = end;
                        result = new byte[end];
                        Buffer.BlockCopy(bytes, 0, result, 0, end);
                    } finally { GlobalUnlock(memory); }
                } finally { CloseClipboard(); }
            });
            size = n;
            return result;
        }

        // The clipboard's file list (CF_HDROP, an Explorer copy) as full paths; null without one.
        public static string[] GetFiles() {
            string[] result = null;
            OnSta(delegate () {
                if (!Clipboard.ContainsFileDropList()) { return; }
                System.Collections.Specialized.StringCollection list = Clipboard.GetFileDropList();
                result = new string[list.Count];
                list.CopyTo(result, 0);
            });
            return result;
        }

        // One clipboard write of an Explorer copy: the paths as a file drop, Preferred
        // DropEffect copy (1) so a paste copies, and the text when not empty.
        public static void SetFiles(string[] paths, string text) {
            OnSta(delegate () {
                DataObject data = new DataObject();
                data.SetData(DataFormats.FileDrop, true, paths);
                data.SetData("Preferred DropEffect", false, new MemoryStream(BitConverter.GetBytes(1)));
                if (!string.IsNullOrEmpty(text)) { data.SetData(DataFormats.UnicodeText, true, text); }
                Clipboard.SetDataObject(data, true, 10, 100);
            });
        }
    }
}
'@
$script:BvClipDir = Join-Path ([System.IO.Path]::GetTempPath()) 'BridgeVM-clip'
$script:BvClipImageReady = $null
# Like BvClipSeq for CLIPGET: the image part is read again only after a change.
$script:BvClipImgSeq = [uint32]4294967295
$script:BvClipImgDesc = '0 0 0 - -'

function Initialize-ClipImage {
    if ($null -eq $script:BvClipImageReady) {
        try {
            Add-Type -TypeDefinition $script:BvClipImageSource -ReferencedAssemblies System.Windows.Forms, System.Drawing -ErrorAction Stop
            [void][System.IO.Directory]::CreateDirectory($script:BvClipDir)
            $script:BvClipImageReady = $true
        } catch {
            Log ('CLIP IMAGE unavailable: ' + $_.Exception.Message)
            $script:BvClipImageReady = $false
        }
    }
    return $script:BvClipImageReady
}

# The image part of CLIPX: <w> <h> <bytes> <sha256|-> <b64(path)|->. A readable
# image within the limits is written to guest.png for the host's GET; the previous
# copy's file goes first. A failed read counts as no image (Test-ClipRetry reads it again).
function Get-ClipImageDescriptor {
    $seq = $K::GetClipboardSequenceNumber()
    if ($seq -eq $script:BvClipImgSeq) { return $script:BvClipImgDesc }
    $desc = '0 0 0 - -'
    if ($script:BvClipImageReady) {
        try {
            $guestPath = $script:BvClipDir + '\guest.png'
            [void][System.IO.Directory]::CreateDirectory($script:BvClipDir)
            [System.IO.File]::Delete($guestPath)
            $width = 0
            $height = 0
            $png = [BridgeVM.BvClipImage]::Get([ref]$width, [ref]$height)
            if ($null -eq $png) {
                $desc = '{0} {1} 0 - -' -f $width, $height
            } elseif ($png.Length -gt [BridgeVM.BvClipImage]::MaxBytes) {
                $desc = '{0} {1} {2} - -' -f $width, $height, $png.Length
            } else {
                [System.IO.File]::WriteAllBytes($guestPath, $png)
                $desc = '{0} {1} {2} {3} {4}' -f $width, $height, $png.Length, [BridgeVM.BvClipImage]::Sha256Hex($png), [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($guestPath))
            }
        } catch {
            Log ('CLIPX image read failed: ' + $_.Exception.Message)
            if (Test-ClipRetry 'image' $seq) { return '0 0 0 - -' }
            $desc = '0 0 0 - -'
        }
    }
    $script:BvClipImgDesc = $desc
    $script:BvClipImgSeq = $seq
    return $desc
}

$script:BvClipHtmlSeq = [uint32]4294967295
$script:BvClipHtmlPart = '0 -'
# The clipboard's "HTML Format" bytes (Bytes, null without) and their size.
function Read-ClipHtml {
    $size = 0
    $bytes = [BridgeVM.BvClipImage]::GetHtml([ref]$size)
    return @{ Bytes = $bytes; Size = $size }
}
# The HTML part of CLIPXH: <bytes> <b64(cf_html)|->, read again only after a change.
# Over the limit it names the size only; a failed read counts as no HTML (and is retried).
function Get-ClipHtmlPart {
    $seq = $K::GetClipboardSequenceNumber()
    if ($seq -eq $script:BvClipHtmlSeq) { return $script:BvClipHtmlPart }
    $part = '0 -'
    if ($script:BvClipImageReady) {
        try {
            $html = Read-ClipHtml
            if ($null -ne $html.Bytes) { $part = '{0} {1}' -f $html.Bytes.Length, [System.Convert]::ToBase64String($html.Bytes) }
            elseif ($html.Size -gt 0) { $part = '{0} -' -f $html.Size }
        } catch {
            Log ('CLIPXH html read failed: ' + $_.Exception.Message)
            if (Test-ClipRetry 'html' $seq) { return $part }
        }
    }
    $script:BvClipHtmlPart = $part
    $script:BvClipHtmlSeq = $seq
    return $part
}

$script:BvClipFilesSeq = [uint32]4294967295
$script:BvClipFilesPart = '0 -'
# <count> <b64(list)|-> of these paths and all below them: the files part of CLIPXF, and DRAGOUT's.
function Get-FilesPart([string[]]$files, [int]$max) {
    $sb = New-Object System.Text.StringBuilder
    $count = 0
    $pending = New-Object System.Collections.Generic.Stack[object]
    for ($i = $files.Length - 1; $i -ge 0; $i--) { $pending.Push(@($files[$i], 1)) }
    while ($pending.Count -gt 0 -and $count -le $max) {
        $entry = $pending.Pop()
        $path = [string]$entry[0]
        $io = Get-IoPath $path
        if ([System.IO.Directory]::Exists($io)) {
            # Windows' hidden links to old folder names, such as My Music in Documents: listing one is denied.
            if (([int][System.IO.File]::GetAttributes($io) -band 0x406) -eq 0x406) { continue }
            [void]$sb.Append('1|').Append($entry[1]).Append('|0|0|').Append($path).Append("`n")
            $children = @([System.IO.Directory]::GetFileSystemEntries($io))
            [System.Array]::Sort($children, [System.StringComparer]::OrdinalIgnoreCase)
            for ($j = $children.Length - 1; $j -ge 0; $j--) {
                $pending.Push(@([System.IO.Path]::Combine($path, [System.IO.Path]::GetFileName($children[$j])), 0))
            }
        } elseif ([System.IO.File]::Exists($io)) {
            $info = New-Object System.IO.FileInfo $io
            [void]$sb.Append('0|').Append($entry[1]).Append('|').Append($info.Length).Append('|').Append($info.LastWriteTimeUtc.Ticks).Append('|').Append($path).Append("`n")
        } else { continue }
        $count++
    }
    if ($count -gt $max) { return '{0} -' -f $count }
    if ($count -gt 0) { return '{0} {1}' -f $count, [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($sb.ToString())) }
    return '0 -'
}
# The files part of CLIPXF: <count> <b64(list)|->, read again only after a change. The list has one
# line per entry, <isDir>|<top>|<bytes>|<mtime>|<full path>: each copied item that still exists (top
# 1), and below a copied folder every file and folder in it (top 0, after their folder). A folder has
# 0 bytes and mtime 0; a file's mtime (LastWriteTimeUtc ticks) tells the host an edited file from
# the copy it already has. Past FilesMax entries the listing stops and names the count only (FilesMax + 1). A failed
# read counts as no files (and is retried). A host whose copy is past 256 entries or 64 MiB fetches it with GETRANGE.
function Get-ClipFilesPart {
    $seq = $K::GetClipboardSequenceNumber()
    if ($seq -eq $script:BvClipFilesSeq) { return $script:BvClipFilesPart }
    $part = '0 -'
    if ($script:BvClipImageReady) {
        try {
            $files = [BridgeVM.BvClipImage]::GetFiles()
            if ($null -ne $files) { $part = Get-FilesPart $files ([BridgeVM.BvClipImage]::FilesMax) }
        } catch {
            Log ('CLIPXF files read failed: ' + $_.Exception.Message)
            if (Test-ClipRetry 'files' $seq) { return $part }
        }
    }
    $script:BvClipFilesPart = $part
    $script:BvClipFilesSeq = $seq
    return $part
}

# A CLIPSETFILES path, relative to one copy's folder: every part is a name (not empty, . or ..)
# without a drive, stream or wildcard character or a control character, so it stays in that folder.
function Test-ClipRel([string]$rel) {
    if ([string]::IsNullOrEmpty($rel)) { return $false }
    foreach ($part in $rel.Split('\')) {
        if ($part -eq '' -or $part -eq '.' -or $part -eq '..' -or $part.IndexOfAny([char[]]':/*?"<>|') -ge 0) { return $false }
        foreach ($c in $part.ToCharArray()) { if ([int]$c -lt 32) { return $false } }
    }
    return $true
}
# <<< clipboard images

# One-shot sanity probe: does CreateFile work AT ALL in this process context, and
# what does the port's GetLastError actually mean? Opening \\.\C: (a known-good
# device) isolates a vioser-specific open failure from a general P/Invoke / token
# problem. FormatMessage turns the numeric gle (e.g. 203) into readable text.
function Win32Msg([int]$code) {
    try { return (New-Object System.ComponentModel.Win32Exception($code)).Message } catch { return "?" }
}
# Test a plain file first (ntdll.dll always exists) to prove the P/Invoke itself
# works with the [uint32] access constants; then \\.\C: for device access.
$probeF = $K::CreateFile('C:\Windows\System32\ntdll.dll', $GENERIC_READ, $FILE_SHARE_RW, [IntPtr]::Zero, $OPEN_EXISTING, 0, [IntPtr]::Zero)
$probeFGle = Gle
if (Is-BadHandle $probeF) {
    Log "SANITY open ntdll.dll FAILED gle=$probeFGle ($(Win32Msg $probeFGle)) -- CreateFile P/Invoke is broken"
} else {
    Log "SANITY open ntdll.dll OK -- CreateFile P/Invoke works"
    [void]$K::CloseHandle($probeF)
}
$probeC = $K::CreateFile('\\.\C:', $GENERIC_READ, $FILE_SHARE_RW, [IntPtr]::Zero, $OPEN_EXISTING, 0, [IntPtr]::Zero)
$probeGle = Gle
if (Is-BadHandle $probeC) {
    Log "SANITY open \\.\C: FAILED gle=$probeGle ($(Win32Msg $probeGle))"
} else {
    Log "SANITY open \\.\C: OK -- device CreateFile works; a port failure is vioser-specific"
    [void]$K::CloseHandle($probeC)
}

# Guest tools identity. The app installs and updates exactly these files and
# hashes them the same way (agent_console/agent_update.rs): SHA-256 over one
# "<name> <sha256 hex|missing>" line per file, in this order. READY carries the
# first 16 hex digits; the app updates an agent whose READY has none or another.
function Get-BvAgentId([string]$Dir) {
    $files = @('bvagent.ps1', 'bvagent-input.ps1', 'bvagent-unicode-input.cs', 'bvagent-key-input.cs', 'bvagent-pointer-input.cs', 'bvagent-text-packets.cs', 'bvagent-text-packets-arm64.dll', 'bvagent-window-inventory.ps1', 'bv-window-inventory.cs', 'bvagent-task.ps1', 'bvagent-update.ps1')
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $list = New-Object System.Text.StringBuilder
        foreach ($name in $files) {
            $path = [System.IO.Path]::Combine($Dir, $name)
            $digest = 'missing'
            if ([System.IO.File]::Exists($path)) {
                $digest = [System.BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($path))).Replace('-', '').ToLowerInvariant()
            }
            [void]$list.Append($name + ' ' + $digest + "`n")
        }
        $all = $sha.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($list.ToString()))
        return [System.BitConverter]::ToString($all, 0, 8).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}
# READY carries the ID, and update=pending while an update to this agent waits
# for the host's Confirm (bvagent-update.ps1 keeps update\pending.txt beside
# the version folders): the host then confirms it whatever it recorded itself.
# 'onbattery': this agent's task keeps running on battery (bvagent-task.ps1).
# Until an agent says so, the host shows Windows the Mac on AC power, since
# Task Scheduler would not start an older agent's task on battery.
function Get-BvReady([string]$Dir, [string]$Id) {
    $ready = 'READY ' + $env:COMPUTERNAME + ' v3-share2 putdata bigfile lssame lswake startapps openfile onbattery print putmtime delcheck dragout display2 appwindows openshare'
    if (-not $Id) { return $ready }
    $ready += ' agent=' + $Id
    $root = Split-Path -Parent $Dir
    if ($root) {
        $pending = [System.IO.Path]::Combine($root, 'update', 'pending.txt')
        try {
            if ([System.IO.File]::Exists($pending) -and ([System.IO.File]::ReadAllText($pending).Trim() -ceq $Id)) { $ready += ' update=pending' }
        } catch { }
    }
    return $ready
}
$bvAgentId = ''
try { $bvAgentId = Get-BvAgentId $PSScriptRoot } catch { Log ('AGENT ID unavailable: ' + $_.Exception.Message) }
Log ('AGENT ID ' + $bvAgentId)
# A printer left running holds again before anything else (print).
Suspend-BvPrinter

# Open the port (retry forever; throwing would kill the process and release the
# singleton mutex, reviving churn). Try-OpenPort logs every candidate tried.
$h = [System.IntPtr]::Zero
$attempt = 0
while ($true) {
    $h = Try-OpenPort
    if (-not (Is-BadHandle $h)) { Log "PORT OPEN ok attempt=$attempt"; break }
    if (($attempt % 20) -eq 0) { Log "PORT OPEN waiting attempt=$attempt (no candidate opened)" }
    $attempt++
    Start-Sleep -Milliseconds 500
}

$bvReady = Get-BvReady $PSScriptRoot $bvAgentId
Write-Line $h $bvReady 'READY'
Log 'READY sent'
Log-PortInfo $h 'after-ready'

# Service loop: run forever. A single failure must not tear the port down, so
# the body is wrapped. On each ~2s idle, poll vioser's port state.
while ($true) {
    try {
        $line = Read-Line $h
        if ($null -eq $line) {
            Log-PortInfo $h 'idle'
            # A start-up auto-hide restore that found no taskbar yet (logon), or could not read its record, tries again.
            if ($null -ne $W) { $W::RetryGiveBack() }
        } elseif (-not [string]::IsNullOrWhiteSpace($line)) {
            $sp = $line.IndexOf(' ')
            $tok = if ($sp -lt 0) { $line } else { $line.Substring(0, $sp) }
            $arg = if ($sp -lt 0) { '' } else { $line.Substring($sp + 1) }
            switch ($tok) {
                'PING' { Write-Line $h 'PONG' 'PONG' }
                { $_ -in @('TEXTINPUT', 'KEYINPUT', 'POINTERINPUT') } { Write-CommandResult $h (Invoke-UnicodeInput $arg $null ($tok -eq 'KEYINPUT') ($tok -eq 'POINTERINPUT')) }
            'INPUTCAPS' {
                # With the READY line: an app that meets this agent later (a resumed Windows) saw no READY.
                $caps = Get-InputCapabilities $arg
                if ($caps.Exit -eq 0) { $caps.Out += "`nBV" + $bvReady }
                Write-CommandResult $h $caps
            }
                'CARET' { Write-CommandResult $h (Get-BvCaret) }
                'CONTROLS' { Write-CommandResult $h (Invoke-BvControls $arg) }
                'STARTAPPS' { Write-CommandResult $h (Get-BvStartApps) }
                'STARTAPP' { Write-CommandResult $h (Start-BvStartApp $arg) }
                'OPENSHARE' { Write-CommandResult $h (Open-BvShare $arg) }
                # App windows (READY appwindows). WINLIST -> 'WIN <hwnd> <pid> <x> <y> <w> <h> <b64 title>
                # [min=1] [fg=1] [exe=<b64>] [own=<hwnd>] [pop=1] [outer=<x>,<y>,<w>,<h>]' lines in z-order,
                # front first, then WINEND; an owned window or popup names the app window it belongs to with
                # own=; outer= is the window rect when it differs from the visible frame. WINBOUNDS takes the
                # same physical-pixel frame. WINMIN, WINRESTORE <hwnd>; SHELLBAR hide|show; WINWATCH on|off.
                # Each mutation answers 'OK <verb>' or 'ERR <verb>'.
                'WINLIST' {
                    # Materialize before writing: a provider failure must not
                    # publish a partial list. ERR alone is the failure terminal.
                    try {
                        $inventoryLines = @(Get-BvWindowInventoryLines)
                        foreach ($inventoryLine in $inventoryLines) {
                            Write-Line $h $inventoryLine 'WIN'
                        }
                        Write-Line $h 'WINEND' 'WINEND'
                    } catch {
                        Log ('WINLIST failed: ' + $_.Exception.Message)
                        Write-Line $h 'ERR WINLIST unavailable' 'ERR'
                    }
                }
                'WINICON' { Write-CommandResult $h (Get-BvWindowIcon $arg) }
                'WINBOUNDS' {
                    # WINBOUNDS <hwnd> <x> <y> <w> <h> -> BvWindow.SetBounds, no z change.
                    $p = $arg -split ' '
                    if ($p.Count -eq 5) {
                        $hw = [IntPtr][long]$p[0]
                        if ($null -ne $W -and $W::SetBounds($hw, [int]$p[1], [int]$p[2], [int]$p[3], [int]$p[4])) {
                            Write-Line $h 'OK WINBOUNDS' 'OK'
                        } else { Write-Line $h 'ERR WINBOUNDS' 'ERR' }
                    } else { Write-Line $h 'ERR WINBOUNDS args' 'ERR' }
                }
                'WINFOCUS' {
                    $hw = [IntPtr][long]$arg
                    if ($null -ne $W -and $W::Focus($hw)) { Write-Line $h 'OK WINFOCUS' 'OK' }
                    else { Write-Line $h 'ERR WINFOCUS' 'ERR' }
                }
                'WINCLOSE' {
                    # WM_CLOSE=0x10 posted, not sent: a hung window must not hang the agent.
                    $hw = [IntPtr][long]$arg
                    if ($null -ne $W -and $W::PostMessage($hw, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)) { Write-Line $h 'OK WINCLOSE' 'OK' }
                    else { Write-Line $h 'ERR WINCLOSE' 'ERR' }
                }
                { $_ -cin @('WINMIN', 'WINRESTORE') } {
                    # Older Tools reject this nonnumeric form. Never fall through to the bare HWND path.
                    if ($tok -ceq 'WINRESTORE' -and $arg.StartsWith('focus:')) {
                        try { $accepted = Invoke-BvWindowFocus $arg } catch { $accepted = $false }
                        if ($accepted) { Write-Line $h 'OK WINRESTORE' 'OK' }
                        else { Write-Line $h 'ERR WINRESTORE' 'ERR' }
                        break
                    }
                    # SW_MINIMIZE(6) or SW_RESTORE(9), posted: a hung window must not hang the agent. A window of a
                    # more privileged process refuses that (UAC's request waiting in the taskbar, consent.exe), so
                    # then WM_SYSCOMMAND(0x112) SC_MINIMIZE or SC_RESTORE is posted, as the taskbar does.
                    [long]$hwnd = 0
                    $showCmd = if ($tok -ceq 'WINMIN') { 6 } else { 9 }
                    $sysCmd = if ($tok -ceq 'WINMIN') { 0xF020 } else { 0xF120 }
                    if ($null -ne $W -and [long]::TryParse($arg, [ref]$hwnd) -and ($W::ShowWindowAsync([IntPtr]$hwnd, $showCmd) -or
                            $W::PostMessage([IntPtr]$hwnd, 0x112, [IntPtr]$sysCmd, [IntPtr]::Zero))) { Write-Line $h ('OK ' + $tok) 'OK' }
                    else { Write-Line $h ('ERR ' + $tok) 'ERR' }
                }
                'SHELLBAR' {
                    # The taskbars, hidden while Windows apps show as Mac windows, with auto-hide on so their
                    # space goes to the apps (TakeBarSpace); this agent's start shows them and gives it back.
                    if ($null -ne $W -and $arg -ceq 'hide') { $W::TakeBarSpace() }
                    if ($null -ne $W -and $arg -ceq 'show') { $W::GiveBackBarSpace(); [void]$W::ShowShellBars($true); Write-Line $h 'OK SHELLBAR' 'OK' }
                    elseif ($null -ne $W -and $arg -ceq 'hide' -and $W::ShowShellBars($false) -gt 0) { Write-Line $h 'OK SHELLBAR' 'OK' }
                    else { Write-Line $h 'ERR SHELLBAR' 'ERR' }
                }
                'WINWATCH' {
                    if (Set-BvWinWatch $arg) { Write-Line $h 'OK WINWATCH' 'OK' } else { Write-Line $h 'ERR WINWATCH' 'ERR' }
                }
                'LINKWATCH' { Write-CommandResult $h (Start-LinkWatch) }
                'PRINTWATCH' { Write-CommandResult $h (Start-PrintWatch $arg) }
                'DISPLAY2' {
                    # DISPLAY2 <w> <h> [<scale>]: the second display's size, in Windows' own list once the device reports it
                    # (RESIZE2), then its scale in percent; without one Windows keeps its own.
                    $size = if ($arg -cmatch '^([1-9][0-9]{2,3}) ([1-9][0-9]{2,3})(?: ([1-5][0-9]{2}))?\z') { @([int]$Matches[1], [int]$Matches[2], [string]$Matches[3]) } else { $null }
                    if ($null -eq $size -or ($size[2] -and $script:BvDisplayScales -cnotcontains $size[2])) { Write-Line $h 'ERR DISPLAY2 args' 'ERR' }
                    elseif (-not (Test-BvSecondDisplay)) { Write-Line $h 'ERR DISPLAY2 none' 'ERR' }
                    else {
                        $shown = [BridgeVM.SecondDisplay]::SetMode($size[0], $size[1]) + "`r`n"
                        $script:BvDisplay2Sized = $true # WINLIST tells its place
                        if ($size[2]) { $shown += [BridgeVM.SecondDisplay]::SetScale($true, [int]$size[2]) + "`r`n" }
                        Write-CommandResult $h @{ Exit = 0; Out = $shown }
                    }
                }
                { $_ -cin @('DISPLAYMODE', 'DISPLAYSCALE') } {
                    # The resident desktop switch and display scale (Invoke-BvDisplay).
                    $r = Invoke-BvDisplay $tok $arg
                    if ($r -is [string]) { Write-Line $h $r 'ERR' } else { Write-CommandResult $h $r }
                }
                { $_ -in @('RUN', 'PS') } {
                    # Every RUN/PS gets its OUT line: the host never resends one and waits for it.
                    try { $r = Invoke-B64 $arg ($tok -eq 'PS') }
                    catch { $r = @{ Exit = 255; Out = 'BridgeVM could not run the command: ' + $_.Exception.Message } }
                    Write-CommandResult $h $r
                }
                'CLIPGET' {
                    # Return the guest Windows clipboard text as CLIP <base64(utf8)> (Update-ClipTextCache).
                    Update-ClipTextCache
                    Write-Line $h ("CLIP " + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($script:BvClipCache))) 'CLIP'
                }
                'CLIPX' {
                    # CLIPGET plus the clipboard image, for hosts that saw IMAGE_PNG:
                    # CLIPX <w> <h> <bytes> <sha256|-> <b64(path)|-> <b64(utf8 text)>.
                    Update-ClipTextCache
                    $image = Get-ClipImageDescriptor
                    Write-Line $h ('CLIPX ' + $image + ' ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($script:BvClipCache))) 'CLIPX'
                }
                'CLIPXH' {
                    # CLIPX plus the clipboard's HTML, for hosts that saw CF_HTML: CLIPXH <w> <h>
                    # <bytes> <sha256|-> <b64(path)|-> <html-bytes> <b64(html)|-> <b64(utf8 text)>.
                    Update-ClipTextCache
                    $image = Get-ClipImageDescriptor
                    $html = Get-ClipHtmlPart
                    Write-Line $h ('CLIPXH ' + $image + ' ' + $html + ' ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($script:BvClipCache))) 'CLIPXH'
                }
                'CLIPXF' {
                    # CLIPXH plus the clipboard's file list (an Explorer copy), for hosts that saw
                    # CF_HDROP: CLIPXF <w> <h> <bytes> <sha256|-> <b64(path)|-> <html-bytes>
                    # <b64(html)|-> <file-count> <b64(list)|-> <b64(utf8 text)>.
                    Update-ClipTextCache
                    $image = Get-ClipImageDescriptor
                    $html = Get-ClipHtmlPart
                    $files = Get-ClipFilesPart
                    Write-Line $h ('CLIPXF ' + $image + ' ' + $html + ' ' + $files + ' ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($script:BvClipCache))) 'CLIPXF'
                }
                'CLIPCAPS' {
                    # CLIPCAPS [PUSH] -> CLIPCAPS [IMAGE_PNG <b64(dir)> CF_HTML CF_HDROP CLIPSETFILES]
                    # [CLIPPUSH]: IMAGE_PNG when this agent can move clipboard images, CF_HTML when it
                    # serves CLIPXH and CLIPSETH, CF_HDROP when it serves CLIPXF and CLIPSETFILES
                    # when it serves that verb (all need the same helper); CLIPPUSH when the host asked
                    # for PUSH and the watcher runs, so Read-Line writes CLIPCHANGED after each
                    # guest clipboard change. A bare CLIPCAPS (older host) turns notices off.
                    $script:BvClipPush = ($arg -ceq 'PUSH') -and (Initialize-ClipWatch)
                    $caps = 'CLIPCAPS'
                    if (Initialize-ClipImage) {
                        $caps += ' IMAGE_PNG ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($script:BvClipDir)) + ' CF_HTML CF_HDROP CLIPSETFILES'
                    }
                    if ($script:BvClipPush) { $caps += ' CLIPPUSH' }
                    Write-Line $h $caps 'CLIPCAPS'
                }
                'CLIPSETIMG' {
                    # CLIPSETIMG <b64(path)> <b64(utf8 text)|-> -> OK CLIPSETIMG <w> <h>: one
                    # clipboard write of the text and the PNG file the host just PUT. The file
                    # becomes guest.png, which CLIPX names until the clipboard changes.
                    try {
                        if (-not (Initialize-ClipImage)) { throw 'clipboard images unavailable' }
                        $parts = $arg.Split(' ')
                        $path = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[0]))
                        $txt = ''
                        if ($parts.Length -ge 2 -and $parts[1] -ne '-') { $txt = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[1])) }
                        $png = [System.IO.File]::ReadAllBytes($path)
                        $size = [BridgeVM.BvClipImage]::Set($png, $txt)
                        $guestPath = $script:BvClipDir + '\guest.png'
                        [System.IO.File]::Delete($guestPath)
                        [System.IO.File]::Move($path, $guestPath)
                        $seq = $K::GetClipboardSequenceNumber()
                        $script:BvClipCache = $txt
                        $script:BvClipSeq = $seq
                        $script:BvClipImgDesc = '{0} {1} {2} {3}' -f $size, $png.Length, [BridgeVM.BvClipImage]::Sha256Hex($png), [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($guestPath))
                        $script:BvClipImgSeq = $seq
                        Write-Line $h ('OK CLIPSETIMG ' + $size) 'OK'
                    } catch { Write-Line $h ('ERR CLIPSETIMG ' + $_.Exception.Message) 'ERR' }
                }
                'CLIPSETH' {
                    # CLIPSETH <b64(utf8 text)|-> <b64(html)> -> OK CLIPSETH: one clipboard write of
                    # the text and the exact "HTML Format" bytes, which CLIPXH then serves as sent.
                    try {
                        if (-not (Initialize-ClipImage)) { throw 'clipboard html unavailable' }
                        $parts = $arg.Split(' ')
                        $txt = ''
                        if ($parts[0] -ne '-') { $txt = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[0])) }
                        $html = [System.Convert]::FromBase64String($parts[1])
                        [BridgeVM.BvClipImage]::SetHtml($txt, $html)
                        $seq = $K::GetClipboardSequenceNumber()
                        $script:BvClipCache = $txt
                        $script:BvClipSeq = $seq
                        $script:BvClipImgDesc = '0 0 0 - -'
                        $script:BvClipImgSeq = $seq
                        $script:BvClipHtmlPart = '{0} {1}' -f $html.Length, $parts[1]
                        $script:BvClipHtmlSeq = $seq
                        Write-Line $h 'OK CLIPSETH' 'OK'
                    } catch { Write-Line $h ('ERR CLIPSETH ' + $_.Exception.Message) 'ERR' }
                }
                'CLIPSETFILES' {
                    # CLIPSETFILES <copy> <b64(list)> <b64(utf8 text)|-> -> OK CLIPSETFILES <n>: a Mac
                    # file copy the host just PUT (or, past 64 MiB, large-PUT) below
                    # <clipdir>\files\<copy> becomes an Explorer copy. The list has one line per entry,
                    # <isDir>|<path in that folder>; a path that would leave it is refused, listed
                    # folders are created (an empty one too) and listed files must be there. A large
                    # PUT's temporary an agent stopped mid-file left in the copy's folders is deleted
                    # first, so it is never pasted. The n top-level items go on the clipboard
                    # with the text in one write. The previous copy's folder stays for a paste that
                    # may still read it; older ones are deleted, so copies made in Finder (each pushed
                    # at once, up to 16 GiB) don't pile up in Windows' Temp folder.
                    try {
                        if (-not (Initialize-ClipImage)) { throw 'clipboard files unavailable' }
                        $parts = $arg.Split(' ')
                        if ($parts.Length -lt 2 -or $parts[0] -notmatch '^[0-9]{1,19}$') { throw 'bad copy' }
                        $base = $script:BvClipDir + '\files'
                        $root = $base + '\' + $parts[0]
                        $tops = New-Object System.Collections.Generic.List[string]
                        $dirs = New-Object System.Collections.Generic.List[string]
                        $dirs.Add($root)
                        $listed = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
                        foreach ($line in [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[1])).Split("`n")) {
                            if ($line -eq '') { continue }
                            $rel = $line.Substring([Math]::Min(2, $line.Length))
                            if ($line.Length -lt 3 -or $line[1] -ne '|' -or -not (Test-ClipRel $rel)) { throw ('unsafe path ' + $rel) }
                            $full = $root + '\' + $rel
                            $io = Get-IoPath $full
                            if ($line[0] -eq '1') { [void][System.IO.Directory]::CreateDirectory($io); $dirs.Add($full) }
                            elseif ($line[0] -ne '0' -or -not [System.IO.File]::Exists($io)) { throw ('missing ' + $rel) }
                            else { [void]$listed.Add($full) }
                            if ($rel.IndexOf('\') -lt 0) { $tops.Add($full) }
                        }
                        if ($tops.Count -eq 0) { throw 'no files' }
                        foreach ($dir in $dirs) {
                            $io = Get-IoPath $dir $true
                            if (-not [System.IO.Directory]::Exists($io)) { continue }
                            foreach ($temp in [System.IO.Directory]::GetFiles($io, '.bridgevm-part-*')) {
                                $leaf = [System.IO.Path]::GetFileName($temp)
                                if ($leaf -cmatch '^\.bridgevm-part-[0-9a-f]{32}$' -and -not $listed.Contains($dir + '\' + $leaf)) { [System.IO.File]::Delete($temp) }
                            }
                        }
                        $txt = ''
                        if ($parts.Length -ge 3 -and $parts[2] -ne '-') { $txt = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[2])) }
                        [BridgeVM.BvClipImage]::SetFiles($tops.ToArray(), $txt)
                        try {
                            [System.IO.Directory]::SetLastWriteTimeUtc((Get-IoPath $root $true), [DateTime]::UtcNow)
                            $olds = @([System.IO.Directory]::GetDirectories($base) | Where-Object { [System.IO.Path]::GetFileName($_) -ne $parts[0] } |
                                Sort-Object { [System.IO.Directory]::GetLastWriteTimeUtc($_) } -Descending)
                            for ($i = 1; $i -lt $olds.Count; $i++) { [System.IO.Directory]::Delete((Get-IoPath $olds[$i] $true), $true) }
                        } catch { Log ('CLIPSETFILES cleanup failed: ' + $_.Exception.Message) }
                        $seq = $K::GetClipboardSequenceNumber()
                        $script:BvClipCache = $txt
                        $script:BvClipSeq = $seq
                        $script:BvClipImgDesc = '0 0 0 - -'
                        $script:BvClipImgSeq = $seq
                        $script:BvClipHtmlPart = '0 -'
                        $script:BvClipHtmlSeq = $seq
                        Write-Line $h ('OK CLIPSETFILES ' + $tops.Count) 'OK'
                    } catch { Write-Line $h ('ERR CLIPSETFILES ' + $_.Exception.Message) 'ERR' }
                }
                'CLIPSET' {
                    # Set the guest Windows clipboard from CLIPSET <base64(utf8)>.
                    # Refresh the CLIPGET cache to the text we just wrote so the
                    # following poll serves it without reopening the clipboard.
                    try {
                        $txt = if ([string]::IsNullOrEmpty($arg)) { '' } else { [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($arg)) }
                        Set-ClipText $txt
                        $script:BvClipCache = $txt
                        $script:BvClipSeq = $K::GetClipboardSequenceNumber()
                        Write-Line $h 'OK CLIPSET' 'OK'
                    } catch { Write-Line $h ("ERR CLIPSET " + $_.Exception.Message) 'ERR' }
                }
                'LS' {
                    # LS <b64(path)> -> LSOK <b64(listing)>; one entry per line as
                    # name|size|isDir(0/1)|mtimeUtc(ISO). Errors -> ERR LS <msg>.
                    try {
                        $path = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($arg))
                        $sb = New-Object System.Text.StringBuilder
                        foreach ($e in Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop) {
                            $sz = if ($e.PSIsContainer) { 0 } else { $e.Length }
                            [void]$sb.AppendLine(('{0}|{1}|{2}|{3}' -f $e.Name, $sz, [int]$e.PSIsContainer, $e.LastWriteTimeUtc.ToString('o')))
                        }
                        Write-Line $h ('LSOK ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($sb.ToString()))) 'LSOK'
                    } catch { Write-Line $h ('ERR LS ' + $_.Exception.Message) 'ERR' }
                }
                'LSCOPY' {
                    # A numbered, one-way folder. It never takes over LSR's root, Quick Access
                    # pin or change watcher. A successful listing promises Save-WindowsCopy.
                    $number = ''
                    try {
                        $number, $encoded = $arg.Split(' ')
                        if ($number -cnotmatch '^[1-9][0-9]*$') { throw 'Invalid folder number.' }
                        $root = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded))
                        $dest = [IO.Path]::GetFullPath($root)
                        $parent = 'C:\BridgeVM Copies'
                        if ([IO.Path]::GetDirectoryName($dest) -ne $parent) { throw 'Invalid copy destination.' }
                        foreach ($dir in @($parent, $dest)) {
                            if (-not [IO.Directory]::Exists($dir)) {
                                if ($script:BvCopyRoots[$number] -eq ($dest + [IO.Path]::DirectorySeparatorChar)) { throw 'The folder is missing.' }
                                [void][IO.Directory]::CreateDirectory($dir)
                            }
                            if ([IO.File]::GetAttributes($dir) -band [IO.FileAttributes]::ReparsePoint) { throw 'Not a folder.' }
                        }
                        $listRoot = Get-IoPath ($dest + [IO.Path]::DirectorySeparatorChar) $true
                        $listing = Get-ShareListing $listRoot
                        $script:BvCopyRoots[$number] = $dest + [IO.Path]::DirectorySeparatorChar
                        $data = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($listing))
                        Write-Line $h ("COPYLS $data $number") 'COPYLS'
                    } catch { Write-Line $h ("ERR LSCOPY $number") 'ERR' }
                }
                'LSR' {
                    # LSR <b64(root)> -> LSOK <b64(listing)>; recursive entries
                    # are relpath|size|isDir(0/1)|mtimeUtc(ISO), with relpath
                    # rooted below <root> and using backslash separators.
                    # LSR <b64(root)> <gen> (READY lssame) -> LSSAME <gen> while the listing
                    # sent with that gen would be sent again, else LSOK <b64(listing)> <its gen>.
                    try {
                        $lsrArgs = $arg.Split(' ')
                        $lsrGen = if ($lsrArgs.Count -gt 1) { $lsrArgs[1] } else { $null }
                        $root = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($lsrArgs[0]))
                        $rootFull = [System.IO.Path]::GetFullPath($root)
                        if (-not $rootFull.EndsWith('\')) { $rootFull = $rootFull + '\' }
                        $script:BvShareRoot = $rootFull
                        Pin-ShareQuickAccess $rootFull
                        # Unchanged since the last listing (share watch): the same reply again.
                        $watched = Watch-ShareRoot $rootFull
                        # LSR <root> <gen> notify opts into one SHARECHANGED between replies.
                        # The ordinary listing interval still covers a missing or failed watcher.
                        if ($watched -and $lsrArgs.Count -gt 2 -and $lsrArgs[2] -ceq 'notify') {
                            if (-not $script:BvShareNotice -and (Initialize-ClipWatch -ReaderOnly)) {
                                try {
                                    $method = [BridgeVM.BvClipWatch].GetMethod('ShareChanged')
                                    $script:BvShareNotice = [Delegate]::CreateDelegate([Action], $method)
                                } catch { Log ('SHARE WATCH notification unavailable: ' + $_.Exception.Message) }
                            }
                        } else { $script:BvShareNotice = $null }
                        if ($script:BvShareWatchReady) { [BridgeVM.BvShareWatch]::Notice = $script:BvShareNotice }
                        # Renamed, moved or deleted, and maybe another folder made in its place: the watcher
                        # went with the old one. One failed listing tells the host, which then takes no
                        # file the next one lacks for deleted.
                        $was = $script:BvShareRootId
                        $script:BvShareRootId = Get-ShareRootId $rootFull
                        if ($was -and $was.StartsWith($rootFull) -and $was -cne $script:BvShareRootId) {
                            $script:BvLsrChanges = [long]-1
                            if ($script:BvShareWatchReady) { [BridgeVM.BvShareWatch]::Forget() }
                            throw 'The shared folder was renamed, moved or deleted.'
                        }
                        $changes = if ($watched) { [BridgeVM.BvShareWatch]::Changes } else { [long]-1 }
                        $now = [System.Diagnostics.Stopwatch]::GetTimestamp()
                        if ($watched -and $script:BvLsrRoot -eq $rootFull -and $script:BvLsrChanges -eq $changes -and ($now - $script:BvLsrAt) -lt $script:BvLsrMaxAgeTicks) {
                            $line = $script:BvLsrLine
                            $lineGen = $script:BvLsrGen
                        } else {
                            # Listed below \\?\ so a path past 260 characters is listed, not an error
                            # that fails the whole listing.
                            $listRoot = Get-IoPath $rootFull $true
                            $line = 'LSOK ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes((Get-ShareListing $listRoot)))
                            $lineGen = [System.Guid]::NewGuid().ToString('N')
                            if ($watched) {
                                $script:BvLsrRoot = $rootFull
                                $script:BvLsrChanges = $changes
                                $script:BvLsrAt = $now
                                $script:BvLsrLine = $line
                                $script:BvLsrGen = $lineGen
                            }
                        }
                        if ($null -eq $lsrGen) {
                            Write-Line $h $line 'LSOK'
                        } elseif ($lsrGen -ceq $lineGen) {
                            Write-Line $h ('LSSAME ' + $lineGen) 'LSSAME'
                        } else {
                            # Only a host copying one way asks whether we keep a conflicting Windows save.
                            $keep = if ($lsrArgs.Count -gt 2 -and $lsrArgs[2] -ceq 'keepcopy') { ' keepcopy' } else { '' }
                            Write-Line $h ($line + ' ' + $lineGen + $keep) 'LSOK'
                        }
                    } catch { Write-Line $h ('ERR LSR ' + $_.Exception.Message) 'ERR' }
                }
                'GET' {
                    # GET <b64(path)> -> GETBEG <b64(path)> <total> <nchunks>,
                    # then N x GETCHUNK <seq> <b64(rawbytes)>, then GETEND <seq>.
                    # Chunks are 24 KiB raw so each base64 line stays reasonable.
                    try {
                        $path = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($arg))
                        # As GETRANGE: ReadAllBytes refuses a file another app has open for writing.
                        $fs = [System.IO.File]::Open((Get-IoPath $path), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
                        try {
                            $bytes = New-Object byte[] $fs.Length
                            $total = 0
                            while ($total -lt $bytes.Length) {
                                $n = $fs.Read($bytes, $total, $bytes.Length - $total)
                                if ($n -le 0) { break }
                                $total += $n
                            }
                        } finally { $fs.Close() }
                        $chunk = 24576
                        $n = [int][System.Math]::Ceiling($total / [double]$chunk)
                        Write-Line $h ('GETBEG ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($path)) + ' ' + $total + ' ' + $n) 'GETBEG'
                        $seq = 0; $off = 0
                        while ($off -lt $total) {
                            $len = [System.Math]::Min($chunk, $total - $off)
                            $slice = New-Object byte[] $len
                            [System.Array]::Copy($bytes, $off, $slice, 0, $len)
                            Write-Line $h ('GETCHUNK ' + $seq + ' ' + [System.Convert]::ToBase64String($slice)) 'GETCHUNK'
                            $off += $len; $seq++
                        }
                        Write-Line $h ('GETEND ' + $seq) 'GETEND'
                    } catch { Write-Line $h ('ERR GET ' + $_.Exception.Message) 'ERR' }
                }
                'GETRANGE' {
                    # GETRANGE <b64(path)> <offset> <length> -> GETBEG <b64(path)> <bytes> <nchunks>
                    # <offset> <size> <mtime>, then GETCHUNK lines and GETEND as GET: up to <length>
                    # bytes from <offset>, with the file's size and time (as LSR lists it) read after
                    # those bytes, so a host that sees either change knows the file changed while it
                    # was copied. Chunks are 768 KiB raw (Write-Bytes sends 32 KiB writes).
                    try {
                        $p = $arg.Split(' ')
                        $path = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($p[0]))
                        $offset = [int64]$p[1]
                        $want = [System.Math]::Min([int64]$p[2], [int64](16 * 1024 * 1024))
                        $io = Get-IoPath $path
                        $fs = [System.IO.File]::Open($io, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
                        try {
                            $len = [int][System.Math]::Max([int64]0, [System.Math]::Min($want, $fs.Length - $offset))
                            $bytes = New-Object byte[] $len
                            $got = 0
                            if ($len -gt 0) {
                                [void]$fs.Seek($offset, [System.IO.SeekOrigin]::Begin)
                                while ($got -lt $len) {
                                    $n = $fs.Read($bytes, $got, $len - $got)
                                    if ($n -le 0) { break }
                                    $got += $n
                                }
                            }
                            $size = $fs.Length
                        } finally { $fs.Close() }
                        $mtime = [System.IO.File]::GetLastWriteTimeUtc($io).ToString('o')
                        $chunk = 786432
                        $n = [int][System.Math]::Ceiling($got / [double]$chunk)
                        Write-Line $h ('GETBEG ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($path)) + ' ' + $got + ' ' + $n + ' ' + $offset + ' ' + $size + ' ' + $mtime) 'GETBEG'
                        $seq = 0; $off = 0
                        while ($off -lt $got) {
                            $take = [System.Math]::Min($chunk, $got - $off)
                            Write-Line $h ('GETCHUNK ' + $seq + ' ' + [System.Convert]::ToBase64String($bytes, $off, $take)) 'GETCHUNK'
                            $off += $take; $seq++
                        }
                        Write-Line $h ('GETEND ' + $seq) 'GETEND'
                    } catch { Write-Line $h ('ERR GETRANGE ' + $_.Exception.Message) 'ERR' }
                }
                'PUT' {
                    # PUT <b64(path)> <b64(rawbytes)> [<mtime ms> [<size> <time>]] -> PUTOK <b64(path)> <bytes>.
                    # Single-chunk write; the host sends the whole file in one line.
                    $script:BvLsrChanges = [long]-1  # our own write: the next LSR lists afresh (share watch)
                    try {
                        $parts = $arg.Split(' ')
                        $path = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[0]))
                        $data = if ($parts.Length -ge 2 -and $parts[1]) { [System.Convert]::FromBase64String($parts[1]) } else { New-Object byte[] 0 }
                        $stage = New-PutStage $path $true
                        $io = $stage.Io
                        try {
                            $stage.Stream.Write($data, 0, $data.Length)
                            $stage.Stream.Close()
                            if ($parts.Length -ge 3) { Set-PutTime $stage.Temp $parts[2] }
                            $savedCopy = Publish-Put $stage.Temp $io $parts[3..4]
                        } finally {
                            $stage.Stream.Close()
                            try { [System.IO.File]::Delete($stage.Temp) } catch { }
                        }
                        Write-PutOK $h $path $data.Length $savedCopy
                    } catch { Write-Line $h ('ERR PUT ' + $_.Exception.Message) 'ERR' }
                }
                'PUTBEG' {
                    # PUTBEG <b64(path)> <total> <nchunks> [<mtime ms> [<size> <time>]] -> OK PUTBEG.
                    # Opens a staged sibling; PUTCHUNK/PUTEND publish it only when complete.
                    $script:BvLsrChanges = [long]-1  # our own write: the next LSR lists afresh (share watch)
                    try {
                        Close-PutStream
                        $parts = $arg.Split(' ')
                        $path = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[0]))
                        $total = [int64]$parts[1]
                        $stage = New-PutStage $path $true
                        $script:BvPutStream = $stage.Stream
                        $script:BvPutTemp = $stage.Temp
                        $script:BvPutPath = $path
                        $script:BvPutTotal = $total
                        $script:BvPutWritten = [int64]0
                        $script:BvPutSeq = 0
                        if ($parts.Length -ge 4) { $script:BvPutTime = $parts[3] }
                        $script:BvPutSeen = $parts[4..5]
                        Write-Line $h 'OK PUTBEG' 'OK'
                    } catch {
                        Close-PutStream
                        Write-Line $h ('ERR PUTBEG ' + $_.Exception.Message) 'ERR'
                    }
                }
                'PUTCHUNK' {
                    # PUTCHUNK <seq> <b64(rawbytes)> -> OK PUTCHUNK <seq>.
                    $script:BvLsrChanges = [long]-1  # our own write: the next LSR lists afresh (share watch)
                    try {
                        if ($null -eq $script:BvPutStream) { throw 'no-open-put' }
                        $sp2 = $arg.IndexOf(' ')
                        $seqText = if ($sp2 -lt 0) { $arg } else { $arg.Substring(0, $sp2) }
                        $payload = if ($sp2 -lt 0) { '' } else { $arg.Substring($sp2 + 1) }
                        $seq = [int]$seqText
                        if ($seq -ne $script:BvPutSeq) {
                            Write-Line $h 'ERR PUTCHUNK seq' 'ERR'
                        } else {
                            $data = if (-not [string]::IsNullOrEmpty($payload)) { [System.Convert]::FromBase64String($payload) } else { New-Object byte[] 0 }
                            try { $script:BvPutStream.Write($data, 0, $data.Length) } catch { Close-PutStream; throw }
                            $script:BvPutWritten += [int64]$data.Length
                            $script:BvPutSeq++
                            Write-Line $h ('OK PUTCHUNK ' + $seq) 'OK'
                        }
                    } catch { Write-Line $h ('ERR PUTCHUNK ' + $_.Exception.Message) 'ERR' }
                }
                'PUTDATA' {
                    # PUTDATA <seq> <chars>, then the payload as its own line of <chars> base64
                    # characters -> OK PUTCHUNK <seq>, as PUTCHUNK. The payload is decoded as it
                    # arrives, as a drop chunk's: a PUTCHUNK line went through Read-Line and
                    # Convert.FromBase64String, about 140 ms per MiB. It is read before any check,
                    # so a refused chunk still leaves the wire on a line boundary.
                    $script:BvLsrChanges = [long]-1  # our own write: the next LSR lists afresh (share watch)
                    try {
                        $p = $arg.Split(' ')
                        $seq = [int]$p[0]
                        $data = Read-DataPayload $h ([int]$p[1])
                        if ($null -eq $script:BvPutStream) { throw 'no-open-put' }
                        if ($seq -ne $script:BvPutSeq) {
                            Write-Line $h 'ERR PUTCHUNK seq' 'ERR'
                        } else {
                            try { $script:BvPutStream.Write($data, 0, $data.Length) } catch { Close-PutStream; throw }
                            $script:BvPutWritten += [int64]$data.Length
                            $script:BvPutSeq++
                            Write-Line $h ('OK PUTCHUNK ' + $seq) 'OK'
                        }
                    } catch { Write-Line $h ('ERR PUTCHUNK ' + $_.Exception.Message) 'ERR' }
                }
                'PUTEND' {
                    # PUTEND <seq> -> PUTOK <b64(path)> <bytes> after byte-count
                    # verification. The terminal reply matches legacy PUT.
                    $script:BvLsrChanges = [long]-1  # our own write: the next LSR lists afresh (share watch)
                    try {
                        if ($null -eq $script:BvPutStream) { throw 'no-open-put' }
                        $seq = [int]$arg
                        $path = $script:BvPutPath
                        $written = $script:BvPutWritten
                        $total = $script:BvPutTotal
                        $expectedSeq = $script:BvPutSeq
                        $time = $script:BvPutTime
                        $script:BvPutStream.Close()
                        if ($seq -ne $expectedSeq) {
                            Write-Line $h 'ERR PUTEND seq' 'ERR'
                        } elseif ($written -ne $total) {
                            Write-Line $h 'ERR PUTEND short' 'ERR'
                        } else {
                            Set-PutTime $script:BvPutTemp $time
                            $savedCopy = Publish-Put $script:BvPutTemp (Get-IoPath $path) $script:BvPutSeen
                            Write-PutOK $h $path $written $savedCopy
                        }
                    } catch {
                        Write-Line $h ('ERR PUTEND ' + $_.Exception.Message) 'ERR'
                    } finally { Close-PutStream }
                }
                'LPUTBEG' {
                    # LPUTBEG <b64(path)> <total> [<mtime ms> [<size> <time>]] -> OK LPUTBEG: a large file's own stream into a
                    # new temporary beside <path> (large put); ERR LPUTBEG disk-full when the volume lacks
                    # <total> bytes plus 2 GiB, the margin the Mac side keeps too (SHARE_FREE_MARGIN): a
                    # share or a copied Finder file never fills Windows to zero.
                    $script:BvLsrChanges = [long]-1  # our own write: the next LSR lists afresh (share watch)
                    try {
                        Close-LargePut
                        $parts = $arg.Split(' ')
                        $path = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[0]))
                        $total = [int64]$parts[1]
                        $io = Get-IoPath $path
                        $free = [int64]::MaxValue
                        try { $free = (New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($path)))).AvailableFreeSpace } catch { }
                        if ($free -lt $total + 2GB) { throw 'disk-full' }
                        $stage = New-PutStage $path
                        $temp = $stage.Temp
                        $stream = $stage.Stream
                        $time = ''
                        if ($parts.Length -ge 3) { $time = $parts[2] }
                        $script:BvLPut = @{ Stream = $stream; Path = $path; Io = $io; Temp = $temp; Total = $total; Written = [int64]0; Seq = 0; Time = $time; Seen = $parts[3..4] }
                        Write-Line $h 'OK LPUTBEG' 'OK'
                    } catch {
                        Close-LargePut
                        Write-Line $h ('ERR LPUTBEG ' + (Get-PutError $_)) 'ERR'
                    }
                }
                'LPUTDATA' {
                    # LPUTDATA <seq> <chars>, then the payload line as PUTDATA -> OK LPUTDATA <seq>. The payload is
                    # read before any check, so a refused chunk still leaves the wire on a line boundary; a
                    # refused chunk ends the file.
                    $script:BvLsrChanges = [long]-1  # our own write: the next LSR lists afresh (share watch)
                    try {
                        $p = $arg.Split(' ')
                        $seq = [int]$p[0]
                        $data = Read-DataPayload $h ([int]$p[1])
                        $put = $script:BvLPut
                        if ($null -eq $put) { throw 'no-open-put' }
                        if ($seq -ne $put.Seq) { throw 'seq' }
                        if ($put.Written + $data.Length -gt $put.Total) { throw 'past-total' }
                        $put.Stream.Write($data, 0, $data.Length)
                        $put.Written += [int64]$data.Length
                        $put.Seq = $put.Seq + 1
                        Write-Line $h ('OK LPUTDATA ' + $seq) 'OK'
                    } catch {
                        Close-LargePut
                        Write-Line $h ('ERR LPUTDATA ' + (Get-PutError $_)) 'ERR'
                    }
                }
                'LPUTEND' {
                    # LPUTEND <chunks> -> PUTOK <b64(path)> <bytes>: the count checked, the temporary flushed to
                    # disk and given the Mac's time, then renamed over <path> in one step.
                    $script:BvLsrChanges = [long]-1  # our own write: the next LSR lists afresh (share watch)
                    try {
                        $put = $script:BvLPut
                        if ($null -eq $put) { throw 'no-open-put' }
                        if ([int]$arg -ne $put.Seq) { throw 'seq' }
                        if ($put.Written -ne $put.Total) { throw 'short' }
                        $put.Stream.Flush($true)
                        $put.Stream.Close()
                        Set-PutTime $put.Temp $put.Time
                        $savedCopy = Publish-Put $put.Temp $put.Io $put.Seen
                        $script:BvLPut = $null
                        Write-PutOK $h $put.Path $put.Written $savedCopy
                    } catch {
                        Close-LargePut
                        Write-Line $h ('ERR LPUTEND ' + (Get-PutError $_)) 'ERR'
                    }
                }
                'LPUTABORT' {
                    # LPUTABORT -> OK LPUTABORT: the large file's temporary is deleted, its target untouched.
                    Close-LargePut
                    Write-Line $h 'OK LPUTABORT' 'OK'
                }
                'DROPCAPS' { if ($null -eq $script:BvDropStream) { Clear-DropStaging }; [void](Test-DropReader); Write-Line $h 'BVDROP_CAPS 1' 'CAPS' }
                'DROPDIR' {
                    # DROPDIR <b64(rel)> -> OK DROPDIR <b64(final name)>: a new folder below the Desktop.
                    try {
                        $target = Resolve-DropTarget (Get-DropRoot) ([System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($arg))) $true
                        [void][System.IO.Directory]::CreateDirectory((Get-IoPath $target))
                        Write-Line $h ('OK DROPDIR ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([System.IO.Path]::GetFileName($target)))) 'OK'
                    } catch { Write-Line $h ('ERR DROPDIR ' + $_.Exception.Message) 'ERR' }
                }
                'DROPBEG' {
                    # DROPBEG <b64(rel)> <size> -> OK DROPBEG <b64(final name)>. Never an existing file:
                    # DROPCHUNK fills a staged copy (Get-DropStaging), DROPEND moves it to the name, and
                    # any failure deletes it.
                    try {
                        Close-DropStream $false
                        $parts = $arg.Split(' ')
                        $total = [int64]$parts[1]
                        $target = Resolve-DropTarget (Get-DropRoot) ([System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[0]))) $false
                        $temp = [System.IO.Path]::Combine((Get-DropStaging $target), ([Guid]::NewGuid().ToString('N') + '.part'))
                        $script:BvDropStream = [System.IO.File]::Open($temp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                        $script:BvDropTemp = $temp
                        $script:BvDropPath = $target
                        $script:BvDropTotal = $total
                        $script:BvDropStart = [System.Diagnostics.Stopwatch]::GetTimestamp()
                        $script:BvDropWriteTicks = [int64]0
                        if ($script:BvDropReader -eq $true) { [BridgeVM.BvDropReader]::ReadTicks = 0; [BridgeVM.BvDropReader]::DecodeTicks = 0 }
                        Log ('DROP BEG ' + $target + ' size=' + $total)
                        Write-Line $h ('OK DROPBEG ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([System.IO.Path]::GetFileName($target)))) 'OK'
                    } catch {
                        Close-DropStream $false
                        Write-Line $h ('ERR DROPBEG ' + $_.Exception.Message) 'ERR'
                    }
                }
                'DROPCHUNK' {
                    # DROPCHUNK <seq> <chars>, then the payload as its own line of <chars> base64
                    # characters -> OK DROPCHUNK <seq>. The payload is consumed before any check, so
                    # a refused chunk still leaves the wire on a line boundary.
                    try {
                        $p = $arg.Split(' ')
                        $dropSeq = [int64]$p[0]
                        $data = Read-DataPayload $h ([int]$p[1])
                        if ($null -eq $script:BvDropStream) { throw 'no-open-drop' }
                        if ($dropSeq -ne $script:BvDropSeq) { throw 'seq' }
                        if ($script:BvDropWritten + $data.Length -gt $script:BvDropTotal) { throw 'too-long' }
                        $t0 = [System.Diagnostics.Stopwatch]::GetTimestamp()
                        $script:BvDropStream.Write($data, 0, $data.Length)
                        $script:BvDropWriteTicks += [System.Diagnostics.Stopwatch]::GetTimestamp() - $t0
                        $script:BvDropWritten += [int64]$data.Length
                        $script:BvDropSeq++
                        Write-DropLine $h ('OK DROPCHUNK ' + $dropSeq)
                    } catch {
                        Close-DropStream $false
                        Write-DropLine $h ('ERR DROPCHUNK ' + $_.Exception.Message)
                    }
                }
                'DROPEND' {
                    # DROPEND <chunks> -> OK DROPEND <bytes> once every byte is written, plus
                    # <b64(final name)> when a file made at the name since DROPBEG moved it.
                    try {
                        if ($null -eq $script:BvDropStream) { throw 'no-open-drop' }
                        if ([int64]$arg -ne $script:BvDropSeq) { throw 'seq' }
                        if ($script:BvDropWritten -ne $script:BvDropTotal) { throw 'short' }
                        # On disk before it has its name, so a crash never shows a cut-short file there.
                        $script:BvDropStream.Flush($true)
                        $script:BvDropStream.Close()
                        $script:BvDropStream = $null
                        # The name was free at DROPBEG; a file made there since keeps it.
                        $final = $script:BvDropPath
                        if ([System.IO.File]::Exists((Get-IoPath $final)) -or [System.IO.Directory]::Exists((Get-IoPath $final))) {
                            $cut = $final.LastIndexOf([char]92)
                            $final = Get-FreeDropPath $final.Substring(0, $cut) $final.Substring($cut + 1) $false
                        }
                        [System.IO.File]::Move($script:BvDropTemp, (Get-IoPath $final))
                        $script:BvDropTemp = ''
                        $written = $script:BvDropWritten
                        $tick = [double][System.Diagnostics.Stopwatch]::Frequency / 1000
                        $readMs = 0; $decodeMs = 0
                        if ($script:BvDropReader -eq $true) { $readMs = [BridgeVM.BvDropReader]::ReadTicks / $tick; $decodeMs = [BridgeVM.BvDropReader]::DecodeTicks / $tick }
                        Log ('DROP END {0} bytes={1} chunks={2} ms={3:F0} read_ms={4:F0} decode_ms={5:F0} write_ms={6:F0}' -f $final, $written, $script:BvDropSeq, (([System.Diagnostics.Stopwatch]::GetTimestamp() - $script:BvDropStart) / $tick), $readMs, $decodeMs, ($script:BvDropWriteTicks / $tick))
                        $reply = 'OK DROPEND ' + $written
                        if ($final -ne $script:BvDropPath) { $reply += ' ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([System.IO.Path]::GetFileName($final))) }
                        Close-DropStream $true
                        Write-Line $h $reply 'OK'
                    } catch {
                        Close-DropStream $false
                        Write-Line $h ('ERR DROPEND ' + $_.Exception.Message) 'ERR'
                    }
                }
                'DROPABORT' { Close-DropStream $false; Write-Line $h 'OK DROPABORT' 'OK' }
                'OPENFILE' { Write-Line $h (Open-BvDropItem $arg) 'OPEN' }
                'DROPAT' { Write-Line $h (Invoke-BvDropAt $arg) 'DROPAT' }
                'DRAGOUT' { Write-Line $h (Invoke-BvDragOut $arg) 'DRAGOUT' }
                'DEL' {
                    # DEL <b64(path)> deletes files only. Directories are never
                    # removed recursively by the shared-folder protocol.
                    $script:BvLsrChanges = [long]-1  # our own write: the next LSR lists afresh (share watch)
                    try {
                        $parts = $arg.Split(' ')
                        $delName = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($parts[0]))
                        $path = Get-IoPath $delName
                        if (Test-Path -LiteralPath $path -PathType Container) {
                            Write-Line $h 'ERR DEL is-dir' 'ERR'
                        } elseif (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                            Write-Line $h 'OK DEL absent' 'OK'
                        } else {
                            # Compare the exact listing stamp and size, not a rounded date.
                            $file = New-Object System.IO.FileInfo($path)
                            if ($parts.Length -ge 3 -and ($file.Length -ne [int64]$parts[1] -or $file.LastWriteTimeUtc.ToString('o') -cne $parts[2])) {
                                Write-Line $h 'OK DEL changed' 'OK'
                            } else {
                                Remove-Item -LiteralPath $path -Force -ErrorAction Stop
                                # Then the folders it left empty, up to but never the shared folder: a folder
                                # renamed or deleted on the Mac leaves no empty copy of its tree here.
                                # Directory.Delete without recursion removes only an empty folder, but a
                                # junction or link whatever it points to, so the walk stops at one.
                                $shareRoot = $script:BvShareRoot
                                try {
                                    $emptyDir = [System.IO.Path]::GetDirectoryName([System.IO.Path]::GetFullPath($delName))
                                    while ($shareRoot -and $emptyDir.Length -gt $shareRoot.Length -and $emptyDir.StartsWith($shareRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                                        $emptyIo = Get-IoPath $emptyDir
                                        if ([System.IO.File]::GetAttributes($emptyIo) -band [System.IO.FileAttributes]::ReparsePoint) { break }
                                        [System.IO.Directory]::Delete($emptyIo)
                                        $emptyDir = [System.IO.Path]::GetDirectoryName($emptyDir)
                                    }
                                } catch { }
                                Write-Line $h 'OK DEL' 'OK'
                            }
                        }
                    } catch { Write-Line $h ('ERR DEL ' + $_.Exception.Message) 'ERR' }
                }
                default { Write-Line $h ("OUT 255 " + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("unknown token: $tok"))) 'OUT' }
            }
            # Not before the first answer, nor with a request waiting: its start takes a moment.
            if (-not $script:BvDragCatcherStarted -and $script:BvLines.Count -eq 0) {
                Initialize-BvLauncher
                if ([BridgeVM.BvDragOut]::Explorer()) { Start-BvDragCatcher }
            }
        }
    } catch {
        Log ("loop error: " + $_.Exception.Message)
        Start-Sleep -Milliseconds 200
    }
}
