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
        // Optional wire tokens after the title: min=1, fg=1, exe=<b64(utf8 exe base name)>.
        public bool Minimized, Foreground;
        public string Exe;
    }

    // The app windows a taskbar would show, in EnumWindows' order: z-order, front first. Bounds are the
    // visible frame (DWM extended frame bounds) in physical pixels, as WINBOUNDS (BvWindow.SetBounds) takes them.
    public static class NativeWindowInventory {
        public const int MaxRows = 4096, MaxBytes = 4194304, MaxVisits = 65536, MaxMillis = 2000;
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
        private static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")]
        private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
        [DllImport("kernel32.dll")]
        private static extern IntPtr OpenProcess(uint access, bool inherit, uint processId);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool QueryFullProcessImageNameW(IntPtr process, uint flags, StringBuilder name, ref int size);
        [DllImport("kernel32.dll")]
        private static extern bool CloseHandle(IntPtr handle);

        // DWMWA_EXTENDED_FRAME_BOUNDS, DWMWA_CLOAKED, GWL_EXSTYLE, GW_OWNER, WS_EX_TOOLWINDOW, WS_EX_APPWINDOW.
        private const uint FrameBounds = 9, Cloaked = 14, Owner = 4;
        private const int ExStyle = -20, ToolWindow = 0x80, AppWindow = 0x40000;
        private static readonly string[] ShellClasses = { "Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd" };

        // The taskbar's rule: visible and not cloaked (another virtual desktop, a suspended Store app), then
        // WS_EX_APPWINDOW, or neither a tool window nor owned (dialogs, menus, tooltips). The desktop and the
        // taskbars are never app windows.
        private static bool IsAppWindow(IntPtr hwnd) {
            if (!IsWindowVisible(hwnd)) return false;
            int cloaked;
            if (DwmGetWindowAttribute(hwnd, Cloaked, out cloaked, 4) == 0 && cloaked != 0) return false;
            int style = GetWindowLong(hwnd, ExStyle);
            if ((style & AppWindow) == 0 && ((style & ToolWindow) != 0 || GetWindow(hwnd, Owner) != IntPtr.Zero)) return false;
            var name = new StringBuilder(257);
            GetClassNameW(hwnd, name, name.Capacity);
            return Array.IndexOf(ShellClasses, name.ToString()) < 0;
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

        private static InventoryWindow Read(IntPtr hwnd, IntPtr foreground, Dictionary<uint, string> names) {
            if (!IsAppWindow(hwnd)) return null;
            var text = new StringBuilder(16385);
            int length = GetWindowTextW(hwnd, text, text.Capacity);
            if (length == 0) return null;
            if (length >= 16384) throw new InvalidOperationException("window title limit");
            string title = text.ToString();
            if (String.IsNullOrWhiteSpace(title)) return null;
            uint pid;
            if (GetWindowThreadProcessId(hwnd, out pid) == 0 || pid == 0) return null;
            Rect bounds;
            if (DwmGetWindowAttribute(hwnd, FrameBounds, out bounds, 16) != 0 && !GetWindowRect(hwnd, out bounds)) return null;
            long width = (long)bounds.Right - bounds.Left, height = (long)bounds.Bottom - bounds.Top;
            if (width <= 0 || height <= 0 || width > Int32.MaxValue || height > Int32.MaxValue) return null;
            long handle = hwnd.ToInt64();
            if (handle <= 0) throw new InvalidOperationException("invalid window handle");
            return new InventoryWindow { Handle = handle.ToString(CultureInfo.InvariantCulture),
                ProcessId = pid, X = bounds.Left, Y = bounds.Top, Width = (int)width, Height = (int)height, Title = title,
                Minimized = IsIconic(hwnd), Foreground = hwnd == foreground, Exe = ExeName(pid, names) };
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
            var rows = new List<InventoryWindow>();
            var handles = new HashSet<string>();
            var names = new Dictionary<uint, string>();
            IntPtr foreground = GetForegroundWindow();
            var clock = Stopwatch.StartNew();
            var utf8 = new UTF8Encoding(false, true);
            int visits = 0, bytes = 0;
            Exception failure = null;
            WindowCallback callback = delegate(IntPtr hwnd, IntPtr context) {
                try {
                    if (++visits > MaxVisits || clock.ElapsedMilliseconds >= MaxMillis)
                        throw new InvalidOperationException("window enumeration visit/time limit");
                    InventoryWindow row = Read(hwnd, foreground, names);
                    if (row == null) return true;
                    bytes += 128 + ((utf8.GetByteCount(row.Title) + 2) / 3) * 4;
                    if (rows.Count >= MaxRows || bytes > MaxBytes || !handles.Add(row.Handle))
                        throw new InvalidOperationException("window enumeration row/byte/duplicate limit");
                    rows.Add(row);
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
            return rows.ToArray();
        }
    }
}
