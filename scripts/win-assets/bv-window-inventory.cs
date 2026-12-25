// Native callbacks remain entirely in compiled C#, never PowerShell scriptblocks.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;

namespace BridgeVM {
    public sealed class InventoryWindow {
        public string Handle;
        public uint ProcessId;
        public int X, Y, Width, Height;
        public string Title;
        // Optional wire tokens after the title: min=1, fg=1, exe=<b64(utf8 exe base name)>, own=<hwnd>, pop=1.
        public bool Minimized, Foreground;
        public string Exe;
        // A window of the listed app window Owner: owned (a dialog, a message box) or, with Popup, a popup
        // without a caption bar (a menu, a drop-down list). One without a title has its class name as title.
        // A Popup without an Owner is a shell flyout (Start, Search, Quick Settings), listed first.
        public string Owner;
        public bool Popup;
        // A shell flyout that never takes the keys, read from the shell's window bands: listed while shown (WithNotifications).
        public bool Flyout;
        // The taskbar while Windows shows it (App Windows hides it unless asked to show it), titled Taskbar: a Popup
        // of no app window (bar=1). Read on its own (ReadTaskbar), not in the walk.
        public bool Bar;
        // The window rect (GetWindowRect, physical pixels): the visible frame and Windows' invisible resize border
        // around it, where the host lets the pointer reach Windows. OuterWidth 0 when it was not read; the wire's
        // outer=<x>,<y>,<w>,<h> token only when it differs from the visible frame.
        public int OuterX, OuterY, OuterWidth, OuterHeight;
        // An app window Windows lets the user resize (a sizing border) that is neither minimized nor maximized
        // (resize=1): the host lets the Mac resize its Mac window too (Window > Move & Resize), which WINBOUNDS
        // gives Windows.
        public bool Resizable;
    }

    // The app windows a taskbar would show and the windows that belong to them, in EnumWindows' order: z-order,
    // front first, after an open shell flyout. Bounds are the visible frame (DWM extended frame bounds) in physical
    // pixels, as WINBOUNDS (BvWindow.SetBounds) takes them; the window rect around it is read too (InventoryWindow.OuterX).
    public static class NativeWindowInventory {
        public const int MaxRows = 4096, MaxBytes = 4194304, MaxVisits = 65536, MaxMillis = 2000, MaxTitle = 16383;
        [StructLayout(LayoutKind.Sequential)]
        private struct Rect { public int Left, Top, Right, Bottom; }
        [UnmanagedFunctionPointer(CallingConvention.Winapi)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private delegate bool WindowCallback(IntPtr hwnd, IntPtr context);
        [DllImport("user32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool EnumWindows(WindowCallback callback, IntPtr context);
        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int GetWindowTextW(IntPtr hwnd, StringBuilder text, int count);
        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);
        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetWindowRect(IntPtr hwnd, out Rect bounds);
        [DllImport("user32.dll")]
        private static extern int GetWindowRgnBox(IntPtr hwnd, out Rect box);
        [DllImport("dwmapi.dll")]
        private static extern int DwmGetWindowAttribute(IntPtr hwnd, uint attribute, out Rect bounds, int size);
        [DllImport("dwmapi.dll")]
        private static extern int DwmGetWindowAttribute(IntPtr hwnd, uint attribute, out int value, int size);
        [DllImport("user32.dll", EntryPoint = "GetWindowLongW")]
        private static extern int GetWindowLong(IntPtr hwnd, int index);
        [DllImport("user32.dll")]
        private static extern IntPtr GetWindow(IntPtr hwnd, uint command);
        [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int GetClassNameW(IntPtr hwnd, StringBuilder name, int count);
        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool IsIconic(IntPtr hwnd);
        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool IsZoomed(IntPtr hwnd);
        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();
        [StructLayout(LayoutKind.Sequential)]
        private struct Point { public int X, Y; }
        [DllImport("user32.dll")]
        private static extern IntPtr WindowFromPoint(Point point);
        [DllImport("user32.dll")]
        private static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr FindWindowExW(IntPtr parent, IntPtr after, string className, string title);
        [DllImport("user32.dll")]
        private static extern IntPtr GetDesktopWindow();
        [DllImport("user32.dll")]
        private static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CloseDesktop(IntPtr desktop);
        [DllImport("user32.dll")]
        private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
        [DllImport("kernel32.dll")]
        private static extern IntPtr OpenProcess(uint access, bool inherit, uint processId);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool QueryFullProcessImageNameW(IntPtr process, uint flags, StringBuilder name, ref int size);
        [DllImport("kernel32.dll")]
        private static extern bool CloseHandle(IntPtr handle);

        // DWMWA_EXTENDED_FRAME_BOUNDS, DWMWA_CLOAKED, GW_OWNER, GWL_STYLE, GWL_EXSTYLE, WS_CAPTION, WS_EX_TOOLWINDOW,
        // WS_EX_APPWINDOW, WS_THICKFRAME.
        private const uint FrameBounds = 9, Cloaked = 14, Owner = 4;
        private const int Style = -16, ExStyle = -20, Caption = 0x00C00000, ToolWindow = 0x80, AppWindow = 0x40000;
        private const int SizeBorder = 0x00040000;
        // The desktop and a second display's taskbar are never listed; tooltips neither: hover text a Mac window would
        // only trail. The taskbar is listed while shown, read on its own (ReadTaskbar).
        private const string ShellWindowClass = "Windows.UI.Core.CoreWindow", NotificationHost = "ShellExperienceHost.exe";
        // The shell's flyouts that never take the keys (WS_EX_NOACTIVATE), shown while the app keeps them, seen live:
        // the clipboard history and emoji panel (Win+V, Win+.), an untitled ApplicationFrameWindow (an app's own is
        // ApplicationFrameHost's) beside the caret, 360x400; the snap layouts under a maximize button the pointer
        // rests on, a PopupHost. Both explorer.exe's, in its window bands. Not its light-dismiss overlay over the
        // whole screen, also WS_EX_NOACTIVATE.
        private static readonly string[] FlyoutClasses = { "ApplicationFrameWindow", "Xaml_WindowedPopupClass" };
        private const string FlyoutHost = "explorer.exe";
        private const int NoActivate = 0x08000000;
        // The desktop, the taskbars (the taskbar is read on its own: ReadTaskbar) and tooltips; and the pseudo console's
        // window a Windows Terminal window owns, shown but never drawn: layered without content, click-through, 16x16 at
        // 0,0.
        private static readonly string[] SkippedClasses = { "Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd",
            "tooltips_class32", "PseudoConsoleWindow" };

        // A window the walk keeps until it knows the app windows: an app window, or one that may belong to one.
        private sealed class Candidate {
            public InventoryWindow Row;
            public IntPtr Hwnd;
            public uint Thread;
            public bool App;
        }

        // The image's file name (notepad.exe); null when the process cannot be opened (a protected process).
        private static string ExeName(uint pid, Dictionary<uint, string> names) {
            string name;
            if (names.TryGetValue(pid, out name)) return name;
            IntPtr process = OpenProcess(0x1000, false, pid); // PROCESS_QUERY_LIMITED_INFORMATION
            if (process != IntPtr.Zero) {
                try {
                    var path = new StringBuilder(1024);
                    int size = path.Capacity;
                    if (QueryFullProcessImageNameW(process, 0, path, ref size) && size > 0) {
                        string full = path.ToString(0, size);
                        name = full.Substring(full.LastIndexOf('\\') + 1);
                    }
                } finally { CloseHandle(process); }
            }
            if (String.IsNullOrEmpty(name)) name = null;
            names[pid] = name;
            return name;
        }

        // Visible and not cloaked (another virtual desktop, a suspended Store app). An app window follows the
        // taskbar's rule (TaskbarWindow) and has a title. Any other owned window, and a popup without a caption bar,
        // may belong to an app window (Enumerate decides).
        private static Candidate Read(IntPtr hwnd, IntPtr foreground, Dictionary<uint, string> names) {
            if (!IsWindowVisible(hwnd)) return null;
            int cloaked;
            if (DwmGetWindowAttribute(hwnd, Cloaked, out cloaked, 4) == 0 && cloaked != 0) return null;
            var name = new StringBuilder(257);
            GetClassNameW(hwnd, name, name.Capacity);
            string className = name.ToString();
            if (Array.IndexOf(SkippedClasses, className) >= 0) return null;
            int exStyle = GetWindowLong(hwnd, ExStyle);
            bool owned = ShownOwner(hwnd);
            bool taskbar = TaskbarWindow(exStyle, owned);
            int style = GetWindowLong(hwnd, Style);
            bool popup = (style & Caption) != Caption;
            var text = new StringBuilder(MaxTitle + 2);
            GetWindowTextW(hwnd, text, text.Capacity);
            string title = CleanTitle(text.ToString());
            bool app = taskbar && !String.IsNullOrWhiteSpace(title);
            if (!app && !owned && !popup) return null;
            if (!app && String.IsNullOrWhiteSpace(title)) title = className.Length > 0 ? CleanTitle(className) : "window";
            uint pid;
            uint thread = GetWindowThreadProcessId(hwnd, out pid);
            if (thread == 0 || pid == 0) return null;
            Rect bounds, outer;
            bool framed = DwmGetWindowAttribute(hwnd, FrameBounds, out bounds, 16) == 0;
            if (!framed && !GetWindowRect(hwnd, out bounds)) return null;
            Rect seen = Seen(hwnd, bounds);
            bool narrowed = seen.Left != bounds.Left || seen.Top != bounds.Top || seen.Right != bounds.Right || seen.Bottom != bounds.Bottom;
            bounds = seen;
            long width = (long)bounds.Right - bounds.Left, height = (long)bounds.Bottom - bounds.Top;
            if (width <= 0 || height <= 0 || width > Int32.MaxValue || height > Int32.MaxValue) return null;
            long handle = hwnd.ToInt64();
            if (handle <= 0) throw new InvalidOperationException("invalid window handle");
            var row = new InventoryWindow { Handle = handle.ToString(CultureInfo.InvariantCulture),
                ProcessId = pid, X = bounds.Left, Y = bounds.Top, Width = (int)width, Height = (int)height, Title = title,
                Minimized = IsIconic(hwnd), Foreground = hwnd == foreground, Exe = ExeName(pid, names), Popup = !app && popup };
            row.Resizable = Resizable(app, style, row.Minimized, IsZoomed(hwnd));
            if (framed && !narrowed && GetWindowRect(hwnd, out outer)) {
                long outerWidth = (long)outer.Right - outer.Left, outerHeight = (long)outer.Bottom - outer.Top;
                if (outerWidth > 0 && outerHeight > 0 && outerWidth <= Int32.MaxValue && outerHeight <= Int32.MaxValue) {
                    row.OuterX = outer.Left; row.OuterY = outer.Top; row.OuterWidth = (int)outerWidth; row.OuterHeight = (int)outerHeight;
                }
            }
            return new Candidate { Row = row, Hwnd = hwnd, Thread = thread, App = app };
        }

        // The taskbar's rule, WS_EX_APPWINDOW or neither a tool window nor owned, with an owner that is not shown
        // counting as none, as in Alt+Tab: WinForms and WPF keep a window off the taskbar (ShowInTaskbar = false) by
        // owning it by a hidden window, so it belonged to no app window and showed on the Mac only while it had the
        // keys (a tray app's settings window).
        public static bool TaskbarWindow(int exStyle, bool shownOwner) {
            return (exStyle & AppWindow) != 0 || ((exStyle & ToolWindow) == 0 && !shownOwner);
        }

        // Resizable (resize=1): an app window with a sizing border, in its restored state. A dialog of fixed size is
        // left out (resized by the Mac, its content would not follow), and so is a maximized or minimized window.
        public static bool Resizable(bool app, int style, bool minimized, bool maximized) {
            return app && (style & SizeBorder) != 0 && !minimized && !maximized;
        }

        [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern bool ShowWindowAsync(IntPtr hwnd, int cmd);
        [DllImport("user32.dll")] private static extern bool IsWindowEnabled(IntPtr hwnd);

        // Unlike the Mac app's own numeric WINRESTORE, automation supplies both identifiers.
        // Recheck them here: the request may have waited in the guest command queue.
        public static bool FocusListed(long handle, uint pid) {
            IntPtr hwnd = new IntPtr(handle);
            string id = handle.ToString(CultureInfo.InvariantCulture);
            bool found = false;
            foreach (InventoryWindow row in Enumerate()) {
                if (row.Handle == id && row.ProcessId == pid && !row.Bar && !row.Popup) found = true;
            }
            uint current;
            if (!found || !IsWindowEnabled(hwnd) || ReadOtherDesktop() != null ||
                GetWindowThreadProcessId(hwnd, out current) == 0 || current != pid) return false;
            // SW_RESTORE also unmaximizes ordinary windows. Only use it for minimized ones.
            if (IsIconic(hwnd)) return ShowWindowAsync(hwnd, 9);
            if (SetForegroundWindow(hwnd)) return true;
            // Windows lets only the program with the last input change the front window. An empty mouse event is input.
            mouse_event(0, 0, 0, 0, IntPtr.Zero);
            return SetForegroundWindow(hwnd);
        }

        [DllImport("user32.dll")] private static extern void mouse_event(uint flags, uint x, uint y, uint data, IntPtr extra);

        // Whether a shown window is up the owner chain (bounded).
        private static bool ShownOwner(IntPtr hwnd) {
            IntPtr owner = GetWindow(hwnd, Owner);
            for (int depth = 0; owner != IntPtr.Zero && depth < 64; depth++) {
                if (IsWindowVisible(owner)) return true;
                owner = GetWindow(owner, Owner);
            }
            return false;
        }

        // A window as a row: visible, not cloaked and with a frame, else null. Its title is its text, or its class
        // name.
        private static InventoryWindow ReadShown(IntPtr hwnd, Dictionary<uint, string> names) {
            if (hwnd.ToInt64() <= 0 || !IsWindowVisible(hwnd)) return null;
            int cloaked;
            if (DwmGetWindowAttribute(hwnd, Cloaked, out cloaked, 4) == 0 && cloaked != 0) return null;
            uint pid;
            if (GetWindowThreadProcessId(hwnd, out pid) == 0 || pid == 0) return null;
            Rect bounds;
            if (DwmGetWindowAttribute(hwnd, FrameBounds, out bounds, 16) != 0 && !GetWindowRect(hwnd, out bounds)) return null;
            bounds = Seen(hwnd, bounds);
            long width = (long)bounds.Right - bounds.Left, height = (long)bounds.Bottom - bounds.Top;
            if (width <= 0 || height <= 0 || width > Int32.MaxValue || height > Int32.MaxValue) return null;
            var text = new StringBuilder(MaxTitle + 2);
            GetWindowTextW(hwnd, text, text.Capacity);
            string title = CleanTitle(text.ToString());
            if (String.IsNullOrWhiteSpace(title)) {
                string name = ClassName(hwnd);
                title = name.Length > 0 ? CleanTitle(name) : "window";
            }
            return new InventoryWindow { Handle = hwnd.ToInt64().ToString(CultureInfo.InvariantCulture), ProcessId = pid,
                X = bounds.Left, Y = bounds.Top, Width = (int)width, Height = (int)height, Title = title,
                Exe = ExeName(pid, names) };
        }

        // The click may land on a child from another process (for example, a hosted app).
        // Require its top-level window, not its owner: a dialog or a popup is a different target.
        public static bool WindowHit(string target, int x, int y) {
            IntPtr previous = SetThreadDpiAwarenessContext(new IntPtr(-4));
            if (previous == IntPtr.Zero) return false;
            try {
                IntPtr hwnd = GetForegroundWindow();
                if (hwnd == IntPtr.Zero || IsIconic(hwnd)) return false;
                InventoryWindow row = ReadShown(hwnd, new Dictionary<uint, string>());
                if (row == null || x < row.X || y < row.Y || x >= (long)row.X + row.Width || y >= (long)row.Y + row.Height)
                    return false;
                string current = String.Format(CultureInfo.InvariantCulture, "{0}:{1}:{2},{3},{4},{5}",
                    row.Handle, row.ProcessId, row.X, row.Y, row.Width, row.Height);
                if (current != target) return false;
                IntPtr hit = WindowFromPoint(new Point { X = x, Y = y });
                return hit != IntPtr.Zero && GetAncestor(hit, 2) == hwnd && GetForegroundWindow() == hwnd; // GA_ROOT
            } finally { SetThreadDpiAwarenessContext(previous); }
        }

        private static InventoryWindow ReadForeground(IntPtr hwnd, Dictionary<uint, string> names) {
            InventoryWindow row = ReadShown(hwnd, names);
            if (row != null) row.Foreground = true;
            return row;
        }

        // The taskbar while Windows shows it, as a row titled Taskbar (Bar), else null. Found by its class: once it has
        // the keys, or Search opened from it, the shell keeps it in a window band EnumWindows leaves out (seen live).
        private static InventoryWindow ReadTaskbar(IntPtr foreground, Dictionary<uint, string> names) {
            IntPtr hwnd = FindWindowExW(IntPtr.Zero, IntPtr.Zero, "Shell_TrayWnd", null);
            InventoryWindow row = ReadShown(hwnd, names);
            if (row == null) return null;
            row.Title = "Taskbar";
            row.Bar = true;
            row.Foreground = hwnd == foreground;
            return row;
        }

        // The shell's own windows that are shown, in Windows' order. They are CoreWindows in the shell's window bands,
        // which EnumWindows leaves out, and Windows cloaks them while they are closed; then the shell's flyouts
        // (FlyoutClasses), as Flyout. Bounded like the walk.
        private static List<InventoryWindow> ReadShellWindows(Dictionary<uint, string> names) {
            var rows = new List<InventoryWindow>();
            var classes = new List<string> { ShellWindowClass };
            classes.AddRange(FlyoutClasses);
            foreach (string className in classes) {
                bool flyout = className != ShellWindowClass;
                IntPtr hwnd = IntPtr.Zero;
                for (int visits = 0; visits < MaxVisits; visits++) {
                    hwnd = FindWindowExW(IntPtr.Zero, hwnd, className, null);
                    if (hwnd == IntPtr.Zero) break;
                    if (flyout && (GetWindowLong(hwnd, ExStyle) & NoActivate) == 0) continue;
                    InventoryWindow row = ReadShown(hwnd, names);
                    if (row == null) continue;
                    if (flyout) {
                        if (!String.Equals(row.Exe, FlyoutHost, StringComparison.OrdinalIgnoreCase)) continue;
                        row.Flyout = true;
                    }
                    rows.Add(row);
                }
            }
            return rows;
        }

        // What is seen of a window: its frame, narrowed to its window region's box when it has one (Quick Settings is a
        // 384x936 window whose region shows only its lower 355 rows, seen live; the rest would show the wallpaper on
        // the Mac). Only a simple or complex region whose box meets the frame counts; an empty one (Search reports
        // NULLREGION while shown) or none leaves the frame. Each rect is left, top, right, bottom; the box is relative
        // to the window rect, as GetWindowRgnBox gives it.
        public static int[] SeenFrame(int[] frame, int[] window, int regionKind, int[] box) {
            if (regionKind != 2 && regionKind != 3) return frame; // SIMPLEREGION, COMPLEXREGION
            int left = Math.Max(frame[0], window[0] + box[0]), top = Math.Max(frame[1], window[1] + box[1]);
            int right = Math.Min(frame[2], window[0] + box[2]), bottom = Math.Min(frame[3], window[1] + box[3]);
            return right > left && bottom > top ? new[] { left, top, right, bottom } : frame;
        }

        private static Rect Seen(IntPtr hwnd, Rect frame) {
            Rect box, window;
            int kind = GetWindowRgnBox(hwnd, out box);
            if ((kind != 2 && kind != 3) || !GetWindowRect(hwnd, out window)) return frame;
            int[] seen = SeenFrame(new[] { frame.Left, frame.Top, frame.Right, frame.Bottom },
                new[] { window.Left, window.Top, window.Right, window.Bottom }, kind, new[] { box.Left, box.Top, box.Right, box.Bottom });
            return new Rect { Left = seen[0], Top = seen[1], Right = seen[2], Bottom = seen[3] };
        }

        private static string ClassName(IntPtr hwnd) {
            var name = new StringBuilder(257);
            GetClassNameW(hwnd, name, name.Capacity);
            return name.ToString();
        }

        // A title as the wire carries it (UTF-8): an app can give its window any UTF-16 text (SetWindowTextW), so a
        // lone surrogate becomes U+FFFD and a title longer than MaxTitle is cut there, between code points (the
        // caller reads one unit more). One odd window is listed like any other rather than failing the list.
        public static string CleanTitle(string text) {
            var clean = new StringBuilder(Math.Min(text.Length, MaxTitle));
            for (int i = 0; i < text.Length; i++) {
                bool pair = Char.IsHighSurrogate(text[i]) && i + 1 < text.Length && Char.IsLowSurrogate(text[i + 1]);
                if (clean.Length + (pair ? 2 : 1) > MaxTitle) break;
                if (pair) clean.Append(text[i]).Append(text[++i]);
                else clean.Append(Char.IsSurrogate(text[i]) ? '\uFFFD' : text[i]);
            }
            return clean.ToString();
        }

        // The rows with Windows' foreground window first, as a popup of no app window (pop=1 without own=), when the
        // list does not have it, it is not the desktop or a taskbar (SkippedClasses, foregroundClass) and the
        // list has room for it (MaxRows, as the formatter and the host count); else the rows as they are. The keys go
        // to the foreground window, so the Mac must show it: Start, Search and Quick Settings, a system dialog in the
        // shell's own window bands, which EnumWindows leaves out (Windows Update's restart prompt), or a window the
        // rules above leave out (an untitled popup before its app has a window: Edge's first-run page).
        public static InventoryWindow[] WithForeground(InventoryWindow[] rows, InventoryWindow foreground, string foregroundClass) {
            if (rows.Length >= MaxRows || foreground == null || Array.IndexOf(SkippedClasses, foregroundClass) >= 0) return rows;
            foreach (InventoryWindow row in rows) if (row.Handle == foreground.Handle) return rows;
            foreground.Owner = null;
            foreground.Popup = true;
            var all = new List<InventoryWindow> { foreground };
            all.AddRange(rows);
            return all.ToArray();
        }

        // The rows with the shown notifications (toasts) the list does not have first, as popups of no app window
        // (pop=1 without own=, shown over the app windows and never key), while the list has room (MaxRows); else the
        // rows as they are. A notification shows where Windows shows it, and a click on it reaches it. Only the
        // notification host's windows and the input flyouts (Flyout, which never take the keys): the other shell
        // windows show only while they have the keys, as the foreground row, and Start's own window, over the whole
        // screen and see-through around the menu, is still shown for a moment after Start gives the keys back.
        public static InventoryWindow[] WithNotifications(InventoryWindow[] rows, IList<InventoryWindow> shell) {
            var shown = new List<InventoryWindow>();
            foreach (InventoryWindow window in shell) {
                if (window.Flyout || String.Equals(window.Exe, NotificationHost, StringComparison.OrdinalIgnoreCase)) shown.Add(window);
            }
            return WithPopups(rows, shown);
        }

        // The rows with the `windows` they do not have first, as popups of no app window (pop=1 without own=), while the
        // list has room (MaxRows); else the rows as they are. Also the taskbar (ReadTaskbar), after the popups of the
        // foreground window's thread that belong to no app window: a tray icon's menu, whose app makes a hidden window
        // of the menu's thread the foreground one so the menu closes when a click lands elsewhere (seen live: a #32768
        // menu, and a WinForms ContextMenuStrip with its SysShadow; Explorer's own menus while the taskbar has the
        // keys). Windows sends that thread the keys.
        public static InventoryWindow[] WithPopups(InventoryWindow[] rows, IList<InventoryWindow> windows) {
            var listed = new HashSet<string>();
            foreach (InventoryWindow row in rows) listed.Add(row.Handle);
            var all = new List<InventoryWindow>();
            foreach (InventoryWindow window in windows) {
                if (rows.Length + all.Count >= MaxRows || !listed.Add(window.Handle)) continue;
                window.Owner = null;
                window.Popup = true;
                all.Add(window);
            }
            if (all.Count == 0) return rows;
            all.AddRange(rows);
            return all.ToArray();
        }

        // While Windows shows another desktop (UAC's secure desktop, the lock screen, Ctrl+Alt+Del), that desktop is the
        // whole screen and takes the keys and clicks, but none of its windows are in this desktop's walk: the screen as
        // one row, the desktop window's, else null. This process can open its own desktop but not that one.
        private static InventoryWindow ReadOtherDesktop() {
            IntPtr input = OpenInputDesktop(0, false, 0x0001); // DESKTOP_READOBJECTS
            if (input != IntPtr.Zero) { CloseDesktop(input); return null; }
            IntPtr screen = GetDesktopWindow();
            Rect bounds;
            uint pid;
            if (!GetWindowRect(screen, out bounds) || GetWindowThreadProcessId(screen, out pid) == 0 || pid == 0) return null;
            long width = (long)bounds.Right - bounds.Left, height = (long)bounds.Bottom - bounds.Top;
            if (width <= 0 || height <= 0 || width > Int32.MaxValue || height > Int32.MaxValue) return null;
            return new InventoryWindow { Handle = screen.ToInt64().ToString(CultureInfo.InvariantCulture), ProcessId = pid,
                X = bounds.Left, Y = bounds.Top, Width = (int)width, Height = (int)height, Title = "Windows secure desktop",
                Foreground = true, Popup = true };
        }

        // The rows with that screen first, as a popup of no app window (pop=1 without own=, shown like a flyout, over
        // the app windows), when there is one and the list has room for it; else the rows as they are.
        public static InventoryWindow[] WithOtherDesktop(InventoryWindow[] rows, InventoryWindow screen) {
            if (screen == null || rows.Length >= MaxRows) return rows;
            var all = new List<InventoryWindow> { screen };
            all.AddRange(rows);
            return all.ToArray();
        }

        // An owned window or popup belongs to the first app window in its owner chain; a popup that has none there
        // (a menu, a drop-down list) to the front shown app window of its thread. One that belongs to none is left out.
        private static InventoryWindow[] Belonging(List<Candidate> candidates) {
            var apps = new HashSet<IntPtr>();
            var threads = new Dictionary<uint, string>();
            foreach (Candidate candidate in candidates) {
                if (!candidate.App) continue;
                apps.Add(candidate.Hwnd);
                if (!candidate.Row.Minimized && !threads.ContainsKey(candidate.Thread)) threads[candidate.Thread] = candidate.Row.Handle;
            }
            var rows = new List<InventoryWindow>();
            foreach (Candidate candidate in candidates) {
                if (!candidate.App) {
                    IntPtr owner = GetWindow(candidate.Hwnd, Owner);
                    for (int depth = 0; owner != IntPtr.Zero && !apps.Contains(owner) && depth < 64; depth++)
                        owner = GetWindow(owner, Owner);
                    string front;
                    if (apps.Contains(owner)) candidate.Row.Owner = owner.ToInt64().ToString(CultureInfo.InvariantCulture);
                    else if (candidate.Row.Popup && threads.TryGetValue(candidate.Thread, out front)) candidate.Row.Owner = front;
                    else continue;
                }
                rows.Add(candidate.Row);
            }
            return rows.ToArray();
        }

        // Per-monitor aware v2 on this thread for the walk, as CARET: GetWindowRect then reports physical
        // pixels, the same as the DWM frame bounds, whatever the scale. The thread's context is put back.
        public static InventoryWindow[] Enumerate() {
            IntPtr previous = IntPtr.Zero;
            try { previous = SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
            try { return EnumerateAware(); }
            finally { if (previous != IntPtr.Zero) SetThreadDpiAwarenessContext(previous); }
        }

        private static InventoryWindow[] EnumerateAware() {
            var candidates = new List<Candidate>();
            var handles = new HashSet<string>();
            var names = new Dictionary<uint, string>();
            IntPtr foreground = GetForegroundWindow();
            var clock = Stopwatch.StartNew();
            int visits = 0, bytes = 0;
            Exception failure = null;
            WindowCallback callback = delegate(IntPtr hwnd, IntPtr context) {
                try {
                    if (++visits > MaxVisits || clock.ElapsedMilliseconds >= MaxMillis)
                        throw new InvalidOperationException("window enumeration visit/time limit");
                    Candidate candidate = Read(hwnd, foreground, names);
                    if (candidate == null) return true;
                    bytes += 128 + ((Encoding.UTF8.GetByteCount(candidate.Row.Title) + 2) / 3) * 4;
                    if (candidates.Count >= MaxRows || bytes > MaxBytes || !handles.Add(candidate.Row.Handle))
                        throw new InvalidOperationException("window enumeration row/byte/duplicate limit");
                    candidates.Add(candidate);
                    return true;
                } catch (Exception error) {
                    failure = error;
                    return false;
                }
            };
            bool complete = EnumWindows(callback, IntPtr.Zero);
            int nativeError = Marshal.GetLastWin32Error();
            GC.KeepAlive(callback);
            if (failure != null) throw new InvalidOperationException("window enumeration incomplete", failure);
            if (!complete) throw new Win32Exception(nativeError);
            // Cooperative bound; an enclosing process deadline still owns a stuck native call.
            if (clock.ElapsedMilliseconds >= MaxMillis) throw new InvalidOperationException("window enumeration time limit");
            uint foregroundProcess, foregroundThread = GetWindowThreadProcessId(foreground, out foregroundProcess);
            var popups = new List<InventoryWindow>(); // the foreground thread's popups, then the taskbar: WithPopups
            foreach (Candidate candidate in candidates) {
                bool menu = !candidate.App && candidate.Row.Popup && candidate.Thread == foregroundThread;
                if (menu && foregroundThread != 0) popups.Add(candidate.Row);
            }
            InventoryWindow bar = ReadTaskbar(foreground, names);
            if (bar != null) popups.Add(bar);
            InventoryWindow[] rows = WithForeground(WithPopups(Belonging(candidates), popups), ReadForeground(foreground, names),
                ClassName(foreground));
            return WithOtherDesktop(WithNotifications(rows, ReadShellWindows(names)), ReadOtherDesktop());
        }
    }

    // The icon of the app a window belongs to, for its tile in the Mac's Dock (WINICON).
    public static class WindowIcon {
        public const int Side = 128;
        [StructLayout(LayoutKind.Sequential)]
        private struct PropertyKey { public Guid Format; public int Id; }
        [StructLayout(LayoutKind.Sequential)]
        private struct PropertyValue { public ushort Type, A, B, C; public IntPtr Value, More; }
        [StructLayout(LayoutKind.Sequential)]
        private struct Size { public int Width, Height; }
        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IPropertyStore {
            [PreserveSig] int GetCount(out uint count);
            [PreserveSig] int GetAt(uint index, out PropertyKey key);
            [PreserveSig] int GetValue(ref PropertyKey key, out PropertyValue value);
        }
        [ComImport, Guid("BCC18B79-BA16-442F-80C4-8A59C30C463B"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellItemImageFactory { [PreserveSig] int GetImage(Size size, int flags, out IntPtr bitmap); }
        [DllImport("shell32.dll")]
        private static extern int SHGetPropertyStoreForWindow(IntPtr hwnd, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore store);
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        private static extern int SHCreateItemFromParsingName(string name, IntPtr context, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IShellItemImageFactory item);
        [DllImport("ole32.dll")]
        private static extern int PropVariantClear(ref PropertyValue value);
        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);
        [DllImport("kernel32.dll")]
        private static extern IntPtr OpenProcess(uint access, bool inherit, uint processId);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        private static extern bool QueryFullProcessImageNameW(IntPtr process, uint flags, StringBuilder name, ref int size);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetApplicationUserModelId(IntPtr process, ref int length, StringBuilder id);
        [DllImport("kernel32.dll")]
        private static extern bool CloseHandle(IntPtr handle);
        [DllImport("user32.dll")]
        private static extern IntPtr GetDC(IntPtr hwnd);
        [DllImport("user32.dll")]
        private static extern int ReleaseDC(IntPtr hwnd, IntPtr dc);
        [DllImport("gdi32.dll")]
        private static extern int GetDIBits(IntPtr dc, IntPtr bitmap, uint start, uint lines, byte[] bits, int[] header, uint usage);
        [DllImport("gdi32.dll")]
        private static extern bool DeleteObject(IntPtr handle);

        // Side x Side pixels, BGRA with premultiplied alpha, rows down, deflated; null without one. Asked on a thread
        // of its own: the shell wants an STA, and a slow icon must not hold the agent's input for long.
        public static byte[] Read(long hwnd) {
            byte[] pixels = null;
            var thread = new System.Threading.Thread(delegate() {
                try {
                    foreach (string name in Names(new IntPtr(hwnd))) {
                        byte[] found = Pixels(name);
                        if (found != null) { pixels = found; return; }
                    }
                } catch (Exception) { }
            });
            thread.SetApartmentState(System.Threading.ApartmentState.STA);
            thread.IsBackground = true;
            thread.Start();
            return thread.Join(1000) && pixels != null ? Pack(pixels) : null;
        }

        public static byte[] Pack(byte[] pixels) {
            var packed = new System.IO.MemoryStream();
            using (var deflate = new System.IO.Compression.DeflateStream(packed, System.IO.Compression.CompressionMode.Compress))
                deflate.Write(pixels, 0, pixels.Length);
            return packed.ToArray();
        }

        // What the shell may know the app by: its window's application ID (a Store app's window is
        // ApplicationFrameHost's), its package's, its program.
        private static List<string> Names(IntPtr hwnd) {
            var names = new List<string>();
            Guid iid = typeof(IPropertyStore).GUID;
            IPropertyStore store;
            if (SHGetPropertyStoreForWindow(hwnd, ref iid, out store) == 0) {
                var key = new PropertyKey { Format = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), Id = 5 }; // AppUserModel.ID
                PropertyValue value;
                if (store.GetValue(ref key, out value) == 0) {
                    if (value.Type == 31) names.Add("shell:AppsFolder\\" + Marshal.PtrToStringUni(value.Value)); // VT_LPWSTR
                    PropVariantClear(ref value);
                }
                Marshal.ReleaseComObject(store);
            }
            uint pid;
            GetWindowThreadProcessId(hwnd, out pid);
            IntPtr process = OpenProcess(0x1000, false, pid); // PROCESS_QUERY_LIMITED_INFORMATION
            if (process == IntPtr.Zero) return names;
            try {
                var text = new StringBuilder(1024);
                int length = text.Capacity;
                if (GetApplicationUserModelId(process, ref length, text) == 0) names.Add("shell:AppsFolder\\" + text);
                text = new StringBuilder(1024);
                length = text.Capacity;
                if (QueryFullProcessImageNameW(process, 0, text, ref length)) names.Add(text.ToString());
            } finally { CloseHandle(process); }
            return names;
        }

        private static byte[] Pixels(string name) {
            Guid iid = typeof(IShellItemImageFactory).GUID;
            IShellItemImageFactory item;
            if (SHCreateItemFromParsingName(name, IntPtr.Zero, ref iid, out item) != 0) return null;
            IntPtr bitmap = IntPtr.Zero, dc = IntPtr.Zero;
            try {
                if (item.GetImage(new Size { Width = Side, Height = Side }, 4, out bitmap) != 0) return null; // SIIGBF_ICONONLY
                dc = GetDC(IntPtr.Zero);
                var header = new int[266]; // a BITMAPINFOHEADER and room for a colour table
                header[0] = 40;
                if (GetDIBits(dc, bitmap, 0, 0, null, header, 0) == 0 || header[1] != Side || Math.Abs(header[2]) != Side) return null;
                header = new int[266];
                header[0] = 40; header[1] = Side; header[2] = -Side; header[3] = 1 | 32 << 16; // rows down, 32 bits
                var pixels = new byte[Side * Side * 4];
                return GetDIBits(dc, bitmap, 0, Side, pixels, header, 0) == Side ? pixels : null;
            } finally {
                if (dc != IntPtr.Zero) ReleaseDC(IntPtr.Zero, dc);
                if (bitmap != IntPtr.Zero) DeleteObject(bitmap);
                Marshal.ReleaseComObject(item);
            }
        }
    }
}
