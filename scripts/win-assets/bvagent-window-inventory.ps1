# Resident WINLIST companion: no PowerShell callback crosses the native boundary.
# WIN <hwnd> <pid> <x> <y> <w> <h> <b64(utf8 title)> [min=1] [fg=1] [exe=<b64(utf8 exe name)>] [own=<hwnd>]
# [pop=1] [bar=1] [outer=<x>,<y>,<w>,<h>] [resize=1], one per app window, owned window (own=, the app window it
# belongs to) or popup (pop=1, a menu or drop-down list) in z-order, front first; readers ignore trailing tokens they
# do not know.
# outer= is the window rect around the visible frame (Windows' invisible resize border), only when they differ.
# A pop=1 row without own= is an open shell flyout (Start, Search, Quick Settings), the foreground window, first;
# with bar=1 it is the taskbar, listed while Windows shows it. resize=1: an app window the Mac may resize too.
function ConvertTo-BvWindowInventoryLines {
    param([object[]]$Rows)
    $ErrorActionPreference = 'Stop'
    if ($null -eq $Rows -or $Rows.Count -gt 4096) { throw 'Invalid window inventory size' }
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $handles = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $lines = [Collections.Generic.List[string]]::new()
    [long]$wireBytes = 7 # WINEND plus LF, even for an empty inventory.
    foreach ($row in $Rows) {
        if ($null -eq $row) { throw 'Null window record' }
        $handle = [string]$row.Handle
        [uint64]$number = 0
        if ($handle -cnotmatch '^[1-9][0-9]{0,19}$' -or
            -not [uint64]::TryParse($handle, [ref]$number) -or
            $number.ToString($culture) -cne $handle -or -not $handles.Add($handle)) {
            throw 'Invalid or duplicate window handle'
        }
        [uint32]$wpid = 0
        if (-not [uint32]::TryParse([string]$row.ProcessId, [ref]$wpid) -or $wpid -eq 0) {
            throw 'Invalid window process ID'
        }
        $bounds = [Collections.Generic.List[string]]::new()
        foreach ($name in @('X', 'Y', 'Width', 'Height')) {
            [int]$value = 0
            if (-not [int]::TryParse([string]$row.$name, [Globalization.NumberStyles]::Integer,
                    $culture, [ref]$value) -or ($name -in @('Width', 'Height') -and $value -le 0)) {
                throw 'Invalid window bounds'
            }
            $bounds.Add($value.ToString($culture))
        }
        # Ordinal: -eq is a culture compare that takes a title of only U+FEFF or U+200B for an empty one.
        if ([string]::IsNullOrEmpty([string]$row.Title)) { throw 'Empty window title' }
        $title = [Convert]::ToBase64String($utf8.GetBytes([string]$row.Title))
        $line = 'WIN ' + $handle + ' ' + $wpid.ToString($culture) + ' ' +
            [string]::Join(' ', $bounds.ToArray()) + ' ' + $title
        if ($row.Minimized) { $line += ' min=1' }
        if ($row.Foreground) { $line += ' fg=1' }
        if ($row.Exe) { $line += ' exe=' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$row.Exe)) }
        if ($row.Owner) {
            if ([string]$row.Owner -cnotmatch '^[1-9][0-9]{0,19}$') { throw 'Invalid window owner' }
            $line += ' own=' + [string]$row.Owner
        }
        if ($row.Popup) { $line += ' pop=1' }
        if ($row.Bar) { $line += ' bar=1' }
        if ($row.OuterWidth -gt 0 -and $row.OuterHeight -gt 0) {
            $outer = [string]::Join(',', @(foreach ($name in @('OuterX', 'OuterY', 'OuterWidth', 'OuterHeight')) {
                ([int]$row.$name).ToString($culture) }))
            if ($outer -cne [string]::Join(',', $bounds.ToArray())) { $line += ' outer=' + $outer }
        }
        if ($row.Resizable) { $line += ' resize=1' }
        $wireBytes += $line.Length + 1 # The complete line is ASCII; LF is one byte.
        if ($wireBytes -gt 4194304) { throw 'Window inventory wire budget exceeded' }
        $lines.Add($line)
    }
    return $lines.ToArray()
}
function Get-BvWindowInventoryType {
    $ErrorActionPreference = 'Stop'
    if (-not ('BridgeVM.NativeWindowInventory' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'bv-window-inventory.cs') -ErrorAction Stop
    }
    return [BridgeVM.NativeWindowInventory]
}
# Keep the typed locals out of the resident loop: its file drop target is a path.
function Invoke-BvWindowFocus([string]$Request) {
    $ErrorActionPreference = 'Stop'
    [long]$target = 0; [uint32]$wpid = 0
    if ($Request -cnotmatch '\Afocus:([1-9][0-9]{0,18}):([1-9][0-9]{0,9}):[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z' -or
        -not [long]::TryParse($Matches[1], [ref]$target) -or -not [uint32]::TryParse($Matches[2], [ref]$wpid)) { return $false }
    $inventory = Get-BvWindowInventoryType
    return $inventory::FocusListed($target, $wpid)
}
# >>> controls (CONTROLS <uuid> list|press|set ...)
$script:BvControlsProgram = @'
// The named controls of one window, read, pressed or filled in through UI Automation. Its own program: Guest Tools run
// elevated, and an app that hangs can hold any UI Automation call forever. They start this with Explorer's
// ordinary token (BvDragOut.Run) and end it when its time is up. args[0] is a file with the request,
//   list <hwnd> <pid>
//   press <hwnd> <pid> <type> <b64(name)|-> <b64(automation id)|->
//   set <hwnd> <pid> <type> <b64(name)|-> <b64(automation id)|-> <b64(text)|->
// which its answer replaces, in ASCII lines: ERR <why>, or for a list, each control as it is found
//   <type> <enabled 1|0> <x> <y> <width> <height> <b64(name)|-> <b64(automation id)|-> <-|password|+b64(value)>
// then END complete|partial; for a press or set, SENT <how> just before it, then DONE once the app
// has handled it, or POSTED for a click left in its message queue. SENT alone: it may have happened.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;

static class Controls {
    const int MaxRows = 250, MaxVisits = 3000, MaxMillis = 6000, MaxDepth = 100, MaxName = 256, MaxValue = 1024, PressMillis = 1500;
    const int Bounds = 30001, ControlType = 30003, Name = 30005, Enabled = 30010, AutomationId = 30011, Password = 30019,
        Window = 30020, Offscreen = 30022, Value = 30045, ReadOnly = 30046, RangeValue = 30047, Expanded = 30070, Selected = 30079, Toggled = 30086;
    // From UIA_ButtonControlTypeId (50000) on; null for layout, which is walked but not listed.
    static readonly string[] Types = { "button", null, "checkbox", "combobox", "edit", "link", null, "listitem", null, null,
        null, "menuitem", "progress", "radio", null, "slider", "spinner", null, null, "tab", "text", null, null, null,
        "treeitem", null, null, null, null, "dataitem", "document", "splitbutton", null, null, null, "headeritem" };
    const int ScrollBar = 50014;

    sealed class Refused : Exception { public Refused(string why) : base(why) { } }
    sealed class Row {
        public Element Element; // Null for a plain window.
        public IntPtr Window;
        public string Type, Name, Id, Value;
        public bool Enabled;
        public int X, Y, Width, Height;
    }

    static readonly Stopwatch Clock = Stopwatch.StartNew();
    static readonly List<Row> Rows = new List<Row>();
    static Walker Tree;
    static CacheRequest Cache;
    static int visits;
    static bool partial;
    static StreamWriter list; // Null for a press or set.

    static string Text(object value, int max) {
        string text = value as string ?? "";
        if (text.Length <= max) return text;
        return text.Substring(0, char.IsHighSurrogate(text[max - 1]) ? max - 1 : max);
    }

    static object Cached(Element element, int property) {
        object value;
        // Without defaults: a flag the app does not report is not the same as false.
        element.GetCachedPropertyValueEx(property, 1, out value);
        return value;
    }

    static object Current(Element element, int property) {
        object value;
        element.GetCurrentPropertyValueEx(property, 1, out value);
        return value;
    }

    // What the control shows or how it is set; null when it has none.
    static string Read(Element element, string type) {
        object value;
        if (type == "edit" || type == "document" || type == "combobox") {
            value = Current(element, Value);
            if (value is string) return Text(value, MaxValue);
            element.GetCurrentPattern(10014, out value);
            TextPattern pattern = value as TextPattern;
            if (pattern == null) return null;
            TextRange range;
            string text;
            pattern.DocumentRange(out range);
            range.GetText(MaxValue, out text);
            return Text(text, MaxValue);
        }
        value = Cached(element, Toggled);
        if (value is int) return (int)value == 0 ? "off" : (int)value == 1 ? "on" : "mixed";
        value = Cached(element, Selected);
        if (value is bool) return (bool)value ? "selected" : "not selected";
        value = Cached(element, RangeValue);
        return value is double ? ((double)value).ToString("R", CultureInfo.InvariantCulture) : null;
    }

    // Unless the field is known not to hold a password. The standard Save dialog's file name doesn't say.
    static bool Secret(Element element, object password) {
        return !false.Equals(password) && (password is bool || PasswordBox(element) != false);
    }

    // An ordinary Windows edit box; zero for any other control.
    static IntPtr EditBox(Element element) {
        object window = Current(element, Window);
        IntPtr hwnd = window is int ? new IntPtr((int)window) : IntPtr.Zero;
        return hwnd != IntPtr.Zero && ClassOf(hwnd) == "Edit" ? hwnd : IntPtr.Zero;
    }

    // What an ordinary edit box says itself; null for any other.
    static bool? PasswordBox(Element element) {
        IntPtr hwnd = EditBox(element), mask;
        if (hwnd == IntPtr.Zero || SendMessageTimeout(hwnd, 0xD2, IntPtr.Zero, null, 2, 200, out mask) == IntPtr.Zero) return null; // EM_GETPASSWORDCHAR
        return mask != IntPtr.Zero || (GetWindowLong(hwnd, -16) & 0x20) != 0; // ES_PASSWORD
    }

    static void Visit(Element element, string parentName, int depth) {
        object kind = Cached(element, ControlType);
        int id = kind is int ? (int)kind : 0;
        if (id == ScrollBar) return;
        string type = id >= 50000 && id < 50000 + Types.Length ? Types[id - 50000] : null;
        string name = Text(Cached(element, Name), MaxName);
        object password = Cached(element, Password);
        bool field = type == "edit" || type == "document" || type == "combobox";
        // Only a field known not to be a password field is read, or looked into.
        bool secret = field ? Secret(element, password) : true.Equals(password);
        double[] at = Cached(element, Bounds) as double[];
        if (type != null && !true.Equals(Cached(element, Offscreen)) && at != null && at.Length == 4 &&
            Math.Abs(at[0]) < 65536 && Math.Abs(at[1]) < 65536 && at[2] >= 1 && at[2] < 65536 && at[3] >= 1 && at[3] < 65536 &&
            !(type == "text" && (name.Length == 0 || name == parentName))) {
            if (Rows.Count == MaxRows) { partial = true; return; }
            Row row = new Row();
            row.Element = element;
            row.Type = type;
            row.Name = name;
            row.Id = Text(Cached(element, AutomationId), MaxName);
            row.Enabled = true.Equals(Cached(element, Enabled));
            row.X = (int)Math.Ceiling(at[0]);
            row.Y = (int)Math.Ceiling(at[1]);
            row.Width = (int)Math.Floor(at[2]);
            row.Height = (int)Math.Floor(at[3]);
            if (list != null) row.Value = true.Equals(password) || field && secret && PasswordBox(element) == true ? "password" : "-";
            if (list != null && !secret) {
                string value = null;
                try { value = Read(element, type); } catch (COMException) { } // Listed without its value.
                if (value != null) row.Value = "+" + Convert.ToBase64String(Encoding.UTF8.GetBytes(value));
            }
            // Windows describes the commands of an open Explorer menu twice.
            if (!Rows.Exists(delegate(Row other) {
                return other.Type == type && other.Name == name && other.Id == row.Id && other.X == row.X && other.Y == row.Y &&
                    other.Width == row.Width && other.Height == row.Height;
            })) {
                Rows.Add(row);
                if (list != null) Write(row);
            }
        }
        if (!secret) Children(element, name, depth + 1);
    }

    static void Children(Element parent, string parentName, int depth) {
        if (depth > MaxDepth) { partial = true; return; }
        try {
            Element child;
            Tree.GetFirstChildElementBuildCache(parent, Cache, out child);
            while (child != null && !partial) {
                if (++visits > MaxVisits || Clock.ElapsedMilliseconds > MaxMillis) { partial = true; return; }
                Visit(child, parentName, depth);
                Element next;
                Tree.GetNextSiblingElementBuildCache(child, Cache, out next);
                child = next;
            }
        } catch (COMException) { partial = true; } // The app changed or closed this part meanwhile.
    }

    static void CheckDesktop(IntPtr hwnd, uint pid) {
        if (new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator)) throw new Refused("elevated");
        // The lock screen and an administrator prompt have a desktop of their own.
        IntPtr desktop = OpenInputDesktop(0, false, 1);
        if (desktop == IntPtr.Zero) throw new Refused("desktop");
        StringBuilder name = new StringBuilder(64);
        int needed;
        bool usual = GetUserObjectInformation(desktop, 2, name, name.Capacity * 2, out needed) && name.ToString() == "Default";
        CloseDesktop(desktop);
        if (!usual) throw new Refused("desktop");
        uint owner;
        if (GetWindowThreadProcessId(hwnd, out owner) == 0 || owner != pid || !IsWindowVisible(hwnd) || IsIconic(hwnd))
            throw new Refused("window");
    }

    static string Encode(string text) {
        return text.Length == 0 ? "-" : Convert.ToBase64String(Encoding.UTF8.GetBytes(text));
    }

    // At once, so an app that stops answering halfway still leaves the controls before it.
    static void Write(Row row) {
        list.WriteLine(string.Format(CultureInfo.InvariantCulture, "{0} {1} {2} {3} {4} {5} {6} {7} {8}", row.Type, row.Enabled ? 1 : 0,
            row.X, row.Y, row.Width, row.Height, Encode(row.Name), Encode(row.Id), row.Value));
        list.Flush();
    }

    // UI Automation can't read a dialog that opened inside a sent message (another program's, or its own press): each
    // call hangs. Its ordinary buttons and texts still answer plain window messages.
    static void PlainWindows(IntPtr root) {
        partial = false;
        EnumChildWindows(root, delegate(IntPtr window, IntPtr unused) {
            string kind = ClassOf(window);
            int style = GetWindowLong(window, -16) & 15; // BS_TYPEMASK: push, default, owner-drawn and command link buttons.
            bool button = kind == "Button" && (style <= 1 || style == 11 || style >= 14);
            if (!button && kind != "Static" || !IsWindowVisible(window)) return true;
            StringBuilder text = new StringBuilder(MaxName + 1);
            IntPtr length;
            Rect at;
            if (Rows.Count == MaxRows || Clock.ElapsedMilliseconds > MaxMillis + 1500 || !GetWindowRect(window, out at) ||
                SendMessageTimeout(window, 13, new IntPtr(text.Capacity), text, 2, 200, out length) == IntPtr.Zero) {
                partial = true;
                return false;
            }
            if (!button && text.Length == 0) return true;
            Row row = new Row();
            row.Window = window;
            row.Type = button ? "button" : "text";
            // "&Save" is shown as Save, "&&" as &.
            row.Name = Text(text.ToString().Replace("&&", "\0").Replace("&", "").Replace('\0', '&'), MaxName);
            row.Id = (GetDlgCtrlID(window) & 0xffff).ToString(CultureInfo.InvariantCulture);
            row.Enabled = IsWindowEnabled(window);
            row.X = at.Left;
            row.Y = at.Top;
            row.Width = at.Right - at.Left;
            row.Height = at.Bottom - at.Top;
            row.Value = "-";
            Rows.Add(row);
            if (list != null) Write(row);
            return true;
        }, IntPtr.Zero);
    }

    static string ClassOf(IntPtr window) {
        StringBuilder name = new StringBuilder(256);
        GetClassName(window, name, name.Capacity);
        return name.ToString();
    }

    static Row Find(string type, string name, string id) {
        if (partial) throw new Refused(Rows.Count == MaxRows ? "too-many" : "timeout");
        List<Row> found = Rows.FindAll(delegate(Row row) {
            return row.Type == type && Encode(row.Name) == name && (id == "-" || Encode(row.Id) == id);
        });
        if (found.Count == 0) throw new Refused("missing");
        if (found.Count > 1) throw new Refused("ambiguous");
        Element element = found[0].Element;
        if (element == null) {
            if (!found[0].Enabled) throw new Refused("disabled");
            return found[0];
        }
        // A button can have become another one since the walk (Play, Pause).
        if (Encode(Text(Current(element, Name), MaxName)) != name) throw new Refused("changed");
        if (!true.Equals(Current(element, Enabled))) throw new Refused("disabled");
        object window = Current(element, Window);
        if (window is int) found[0].Window = new IntPtr((int)window);
        return found[0];
    }

    static void Press(StreamWriter output, Row row) {
        Element element = row.Element;
        // UI Automation would send an ordinary button its click and leave the app inside that message for as long as a
        // dialog it opened stays open. Posted, the click is handled like the user's own.
        string kind = row.Window == IntPtr.Zero ? "" : ClassOf(row.Window);
        if (row.Type == "button" && (kind == "Button" || kind.StartsWith("WindowsForms10.BUTTON.", StringComparison.Ordinal))) {
            for (IntPtr window = row.Window; window != IntPtr.Zero; window = GetAncestor(window, 1))
                if (!IsWindowEnabled(window)) throw new Refused("disabled");
            output.WriteLine("SENT click");
            output.Flush();
            if (PostMessage(row.Window, 0xF5, IntPtr.Zero, IntPtr.Zero)) output.WriteLine("POSTED"); // BM_CLICK
            return;
        }
        if (element == null) throw new Refused("unpressable");
        object invoke, toggle, select, expand;
        element.GetCurrentPattern(10000, out invoke);
        element.GetCurrentPattern(10015, out toggle);
        element.GetCurrentPattern(10010, out select);
        element.GetCurrentPattern(10005, out expand);
        bool open = 1.Equals(Current(element, Expanded));
        string pattern = invoke != null ? "invoke" : toggle != null ? "toggle" : select != null ? "select" :
            expand == null ? null : open ? "collapse" : "expand";
        if (pattern == null) throw new Refused("unpressable");
        Act(output, pattern, delegate() {
            if (invoke != null) ((InvokePattern)invoke).Invoke();
            else if (toggle != null) ((TogglePattern)toggle).Toggle();
            else if (select != null) ((SelectionItemPattern)select).Select();
            else if (open) ((ExpandCollapsePattern)expand).Collapse();
            else ((ExpandCollapsePattern)expand).Expand();
        });
    }

    static void Set(StreamWriter output, Row row, string type, string text) {
        Element element = row.Element;
        if (element == null) throw new Refused("unsettable");
        if (type == "combobox") { // The edit box inside it takes the text.
            Row inner = Rows.Find(delegate(Row other) {
                return other.Type == "edit" && other.Element != null && other.X >= row.X && other.Y >= row.Y &&
                    other.X + other.Width <= row.X + row.Width && other.Y + other.Height <= row.Y + row.Height;
            });
            if (inner != null) element = inner.Element;
        }
        if (type != "edit" && type != "document" && type != "combobox") throw new Refused("unsettable");
        // Only a field known not to be a password field.
        if (Secret(element, Current(element, Password))) throw new Refused("password");
        object value;
        element.GetCurrentPattern(10002, out value);
        if (value == null || !false.Equals(Current(element, ReadOnly))) throw new Refused("unsettable");
        IntPtr box = EditBox(element);
        if (box == IntPtr.Zero) {
            Act(output, "value", delegate() { ((ValuePattern)value).SetValue(text); });
            return;
        }
        // As typing does. A Save dialog shows text from SetValue, but saves under the old name.
        text = text.Replace("\r\n", "\n").Replace("\n", "\r\n");
        Act(output, "text", delegate() {
            IntPtr result;
            StringBuilder now = new StringBuilder(text.Length + 2);
            if (SendMessageTimeout(box, 0xB1, IntPtr.Zero, new IntPtr(-1), 2, 400, out result) == IntPtr.Zero || // EM_SETSEL
                SendMessageTimeout(box, 0xC2, new IntPtr(1), new StringBuilder(text), 2, 600, out result) == IntPtr.Zero || // EM_REPLACESEL
                SendMessageTimeout(box, 13, new IntPtr(now.Capacity), now, 2, 400, out result) == IntPtr.Zero || // WM_GETTEXT
                now.ToString() != text) throw new TimeoutException();
        });
    }

    static void Act(StreamWriter output, string pattern, ThreadStart action) {
        output.WriteLine("SENT " + pattern);
        output.Flush();
        // An app can answer only after the dialog this opened is closed: don't hold Guest Tools that long.
        Exception failed = null;
        Thread press = new Thread(delegate() {
            try { action(); } catch (Exception error) { failed = error; }
        });
        press.IsBackground = true;
        press.Start();
        if (press.Join(PressMillis) && failed == null) output.WriteLine("DONE");
    }

    [MTAThread]
    static void Main(string[] args) {
        using (FileStream file = new FileStream(args[0], FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite | FileShare.Delete))
        using (StreamWriter output = new StreamWriter(file)) {
            string[] request = new StreamReader(file).ReadToEnd().Split(' ');
            file.SetLength(0);
            output.NewLine = "\n";
            try {
                // Physical pixels, as the guest's frame and window list.
                SetThreadDpiAwarenessContext(new IntPtr(-4));
                IntPtr hwnd = new IntPtr(long.Parse(request[1], CultureInfo.InvariantCulture));
                CheckDesktop(hwnd, uint.Parse(request[2], CultureInfo.InvariantCulture));
                Automation automation = (Automation)new CUIAutomation();
                Element root;
                automation.CreateCacheRequest(out Cache);
                foreach (int property in new int[] { Bounds, ControlType, Name, Enabled, AutomationId, Password, Offscreen,
                    RangeValue, Selected, Toggled }) Cache.AddProperty(property);
                automation.ControlViewWalker(out Tree);
                automation.ElementFromHandle(hwnd, out root);
                if (request[0] == "list") list = output;
                // A window behind its own dialog takes no input from the user either.
                if (list == null && !IsWindowEnabled(hwnd)) throw new Refused("modal");
                Children(root, "", 0);
                bool plain = partial && Rows.Count == 0;
                if (plain) PlainWindows(hwnd);
                // Not a complete list: what is missing from it may still be there.
                if (plain && list == null && Rows.Count == 0) throw new Refused("timeout");
                if (request[0] == "press") Press(output, Find(request[3], request[4], request[5]));
                else if (request[0] == "set") Set(output, Find(request[3], request[4], request[5]), request[3],
                    request[6] == "-" ? "" : Encoding.UTF8.GetString(Convert.FromBase64String(request[6])));
                else output.WriteLine(partial || plain ? "END partial" : "END complete");
            } catch (Refused why) { output.WriteLine("ERR " + why.Message); }
            catch (Exception error) { output.WriteLine("ERR failed-" + Marshal.GetHRForException(error).ToString("x8")); }
        }
    }

    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")] static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
    [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr desktop);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern bool GetUserObjectInformation(IntPtr obj, int index, StringBuilder name, int bytes, out int needed);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool IsWindowEnabled(IntPtr hwnd);
    [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr hwnd, uint which);
    [DllImport("user32.dll")] static extern int GetDlgCtrlID(IntPtr hwnd);
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr hwnd, int index);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hwnd, out Rect at);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr hwnd, StringBuilder name, int size);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr hwnd, uint message, IntPtr w, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr SendMessageTimeout(IntPtr hwnd, uint message, IntPtr w, StringBuilder l, uint flags, uint ms, out IntPtr result);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr SendMessageTimeout(IntPtr hwnd, uint message, IntPtr w, IntPtr l, uint flags, uint ms, out IntPtr result);
    delegate bool EachWindow(IntPtr hwnd, IntPtr data);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EachWindow each, IntPtr data);
    [StructLayout(LayoutKind.Sequential)] struct Rect { public int Left, Top, Right, Bottom; }
}

// uiautomationclient.h, each interface up to the last method used. The _ methods only hold their place.
[ComImport, Guid("ff48dba4-60ef-4201-aa87-54103eef594e")] class CUIAutomation { }
[ComImport, Guid("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface Automation {
    void _0(); void _1(); void _2();
    void ElementFromHandle(IntPtr hwnd, out Element element);
    void _4(); void _5(); void _6(); void _7(); void _8(); void _9(); void _10();
    void ControlViewWalker(out Walker walker);
    void _12(); void _13(); void _14(); void _15(); void _16();
    void CreateCacheRequest(out CacheRequest request);
}
[ComImport, Guid("d22108aa-8ac5-49a5-837b-37bbb3d7591e"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface Element {
    void _0(); void _1(); void _2(); void _3(); void _4(); void _5(); void _6(); void _7();
    void GetCurrentPropertyValueEx(int property, int ignoreDefault, [MarshalAs(UnmanagedType.Struct)] out object value);
    void _9();
    void GetCachedPropertyValueEx(int property, int ignoreDefault, [MarshalAs(UnmanagedType.Struct)] out object value);
    void _11(); void _12();
    void GetCurrentPattern(int pattern, [MarshalAs(UnmanagedType.IUnknown)] out object value);
}
[ComImport, Guid("b32a92b5-bc25-4078-9c08-d7ee95c48e03"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface CacheRequest {
    void AddProperty(int property);
}
[ComImport, Guid("4042c624-389c-4afc-a630-9df854a541fc"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface Walker {
    void _0(); void _1(); void _2(); void _3(); void _4(); void _5(); void _6();
    void GetFirstChildElementBuildCache(Element element, CacheRequest request, out Element first);
    void _8();
    void GetNextSiblingElementBuildCache(Element element, CacheRequest request, out Element next);
}
[ComImport, Guid("fb377fbe-8ea6-46d5-9c73-6499642d3059"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface InvokePattern {
    void Invoke();
}
[ComImport, Guid("a94cd8b1-0844-4cd6-9d2d-640537ab39e9"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface ValuePattern {
    void SetValue([MarshalAs(UnmanagedType.BStr)] string text);
}
[ComImport, Guid("94cf8058-9b8d-4ab9-8bfd-4cd0a33c8c70"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface TogglePattern {
    void Toggle();
}
[ComImport, Guid("a8efa66a-0fda-421a-9194-38021f3578ea"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface SelectionItemPattern {
    void Select();
}
[ComImport, Guid("619be086-1f4e-4ee4-bafa-210128738730"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface ExpandCollapsePattern {
    void Expand();
    void Collapse();
}
[ComImport, Guid("32eba289-3583-42c9-9c59-3b6d9a1e9b6a"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface TextPattern {
    void _0(); void _1(); void _2(); void _3();
    void DocumentRange(out TextRange range);
}
[ComImport, Guid("a543cc6a-f4ae-494b-8239-c814481187a8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface TextRange {
    void _0(); void _1(); void _2(); void _3(); void _4(); void _5(); void _6(); void _7(); void _8();
    void GetText(int max, [MarshalAs(UnmanagedType.BStr)] out string text);
}
'@
# The program's answer, whole lines only; what it wrote before its time was up still counts.
function Invoke-BvControls([string]$Request) {
    $file = $null
    try {
        if ($Request -cnotmatch '\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12} ((?:list|press|set) [1-9][0-9]{0,18} [1-9][0-9]{0,9}(?: [a-z]{1,16}(?: [A-Za-z0-9+/=-]{1,1400}){2}(?: [A-Za-z0-9+/=-]{1,16400})?)?)\z') { throw 'request' }
        $body = [Text.Encoding]::ASCII.GetBytes($Matches[1])
        Initialize-BvLauncher
        $program = Get-BvProgram 'bvcontrols' $script:BvControlsProgram @()
        # Kept open: the ordinary user's file is never opened again by name.
        $path = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'bvcontrols-' + [guid]::NewGuid().ToString('N'))
        $file = [IO.File]::Open($path, 'CreateNew', 'ReadWrite', 'ReadWrite, Delete')
        $file.Write($body, 0, $body.Length)
        $file.Flush()
        $failed = Start-BvProgram ('"' + $program + '" "' + $path + '"') 10000
        [void]$file.Seek(0, 'Begin')
        $text = [IO.StreamReader]::new($file).ReadToEnd()
        $text = $text.Substring(0, $text.LastIndexOf([char]10) + 1).TrimEnd([char]10)
        if (!$text) { $text = 'ERR ' + $(if ($failed) { $failed } else { 'empty' }) }
        return @{ Exit = 0; Out = $text }
    } catch {
        Log ('CONTROLS failed: ' + $_.Exception.Message)
        return @{ Exit = 1; Out = 'ERR unavailable' }
    } finally {
        if ($file) { $file.Dispose(); try { [IO.File]::Delete($path) } catch { } }
    }
}

# WINICON <hwnd>: the window's app icon (BridgeVM.WindowIcon), base64; exit 1 without one.
function Get-BvWindowIcon([string]$Handle) {
    try {
        [void](Get-BvWindowInventoryType)
        $icon = [BridgeVM.WindowIcon]::Read([long]$Handle)
        if ($null -ne $icon) { return @{ Exit = 0; Out = [Convert]::ToBase64String($icon) } }
    } catch { }
    return @{ Exit = 1; Out = 'none' }
}

function Get-BvWindowInventoryLines {
    $ErrorActionPreference = 'Stop'
    $inventory = Get-BvWindowInventoryType
    $rows = @($inventory::Enumerate())
    $lines = @(ConvertTo-BvWindowInventoryLines -Rows $rows)
    # d2=<x>,<y>,<w>,<h> on the first row: where the second display is on the desktop, once the app has sized it (DISPLAY2).
    if ($script:BvDisplay2Sized -and $lines.Count -gt 0) {
        $place = [BridgeVM.SecondDisplay]::Place()
        if ($null -ne $place) { $lines[0] += ' d2=' + ($place[0..3] -join ',') }
    }
    return $lines
}
