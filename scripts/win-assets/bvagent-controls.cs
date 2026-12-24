// The named controls of one window, read or pressed through UI Automation. Its own program: Guest Tools run
// elevated, and an app that hangs can hold any UI Automation call forever. They start this with Explorer's
// ordinary token (BvDragOut.Run) and end it when its time is up.
//   <out> list <hwnd> <pid>
//   <out> press <hwnd> <pid> <type> <b64(name)|-> <b64(automation id)|->
// <out> then holds ASCII lines: ERR <why>, or
//   CONTROLS <count> complete|partial, and for each control
//   <type> <enabled 1|0> <x> <y> <width> <height> <b64(name)|-> <b64(automation id)|-> <-|password|+b64(value)>
// or, for a press, SENT <pattern> just before it and DONE after it: SENT alone means it may have happened.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;

static class Controls {
    const int MaxRows = 250, MaxVisits = 3000, MaxMillis = 3000, MaxDepth = 100, MaxName = 256, MaxValue = 1024;
    const int Bounds = 30001, ControlType = 30003, Name = 30005, Enabled = 30010, AutomationId = 30011, Password = 30019,
        Offscreen = 30022, Value = 30045, RangeValue = 30047, Expanded = 30070, Selected = 30079, Toggled = 30086;
    // From UIA_ButtonControlTypeId (50000) on; null for layout, which is walked but not listed.
    static readonly string[] Types = { "button", null, "checkbox", "combobox", "edit", "link", null, "listitem", null, null,
        null, "menuitem", "progress", "radio", null, "slider", "spinner", null, null, "tab", "text", null, null, null,
        "treeitem", null, null, null, null, "dataitem", "document", "splitbutton", null, null, null, "headeritem" };
    const int ScrollBar = 50014;

    sealed class Refused : Exception { public Refused(string why) : base(why) { } }
    sealed class Row {
        public Element Element;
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

    static void Visit(Element element, string parentName, int depth) {
        object kind = Cached(element, ControlType);
        int id = kind is int ? (int)kind : 0;
        if (id == ScrollBar) return;
        string type = id >= 50000 && id < 50000 + Types.Length ? Types[id - 50000] : null;
        string name = Text(Cached(element, Name), MaxName);
        object password = Cached(element, Password);
        bool field = type == "edit" || type == "document" || type == "combobox";
        // Only a field known not to be a password field is read, or looked into.
        bool secret = field ? !false.Equals(password) : true.Equals(password);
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
            row.Value = true.Equals(password) ? "password" : "-";
            if (!secret) {
                string value = null;
                try { value = Read(element, type); } catch (COMException) { } // Listed without its value.
                if (value != null) row.Value = "+" + Convert.ToBase64String(Encoding.UTF8.GetBytes(value));
            }
            Rows.Add(row);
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

    static void Press(StreamWriter output, string type, string name, string id) {
        if (partial) throw new Refused("too-many");
        List<Row> found = Rows.FindAll(delegate(Row row) {
            return row.Type == type && Encode(row.Name) == name && (id == "-" || Encode(row.Id) == id);
        });
        if (found.Count == 0) throw new Refused("missing");
        if (found.Count > 1) throw new Refused("ambiguous");
        Element element = found[0].Element;
        // A button can have become another one since the walk (Play, Pause).
        if (Encode(Text(Current(element, Name), MaxName)) != name) throw new Refused("changed");
        if (!true.Equals(Current(element, Enabled))) throw new Refused("disabled");
        object invoke, toggle, select, expand;
        element.GetCurrentPattern(10000, out invoke);
        element.GetCurrentPattern(10015, out toggle);
        element.GetCurrentPattern(10010, out select);
        element.GetCurrentPattern(10005, out expand);
        bool open = 1.Equals(Current(element, Expanded));
        string pattern = invoke != null ? "invoke" : toggle != null ? "toggle" : select != null ? "select" :
            expand == null ? null : open ? "collapse" : "expand";
        if (pattern == null) throw new Refused("unpressable");
        output.WriteLine("SENT " + pattern);
        output.Flush();
        if (invoke != null) ((InvokePattern)invoke).Invoke();
        else if (toggle != null) ((TogglePattern)toggle).Toggle();
        else if (select != null) ((SelectionItemPattern)select).Select();
        else if (open) ((ExpandCollapsePattern)expand).Collapse();
        else ((ExpandCollapsePattern)expand).Expand();
        output.WriteLine("DONE");
    }

    [MTAThread]
    static void Main(string[] args) {
        using (StreamWriter output = new StreamWriter(new FileStream(args[0], FileMode.Create, FileAccess.Write, FileShare.ReadWrite))) {
            output.NewLine = "\n";
            try {
                // Physical pixels, as the guest's frame and window list.
                SetThreadDpiAwarenessContext(new IntPtr(-4));
                IntPtr hwnd = new IntPtr(long.Parse(args[2], CultureInfo.InvariantCulture));
                CheckDesktop(hwnd, uint.Parse(args[3], CultureInfo.InvariantCulture));
                Automation automation = (Automation)new CUIAutomation();
                Element root;
                automation.CreateCacheRequest(out Cache);
                foreach (int property in new int[] { Bounds, ControlType, Name, Enabled, AutomationId, Password, Offscreen,
                    RangeValue, Selected, Toggled }) Cache.AddProperty(property);
                automation.ControlViewWalker(out Tree);
                automation.ElementFromHandle(hwnd, out root);
                Children(root, "", 0);
                if (args[1] == "press") Press(output, args[4], args[5], args[6]);
                else {
                    output.WriteLine("CONTROLS " + Rows.Count + (partial ? " partial" : " complete"));
                    foreach (Row row in Rows)
                        output.WriteLine(string.Join(" ", new string[] { row.Type, row.Enabled ? "1" : "0",
                            row.X.ToString(CultureInfo.InvariantCulture), row.Y.ToString(CultureInfo.InvariantCulture),
                            row.Width.ToString(CultureInfo.InvariantCulture), row.Height.ToString(CultureInfo.InvariantCulture),
                            Encode(row.Name), Encode(row.Id), row.Value }));
                }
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
