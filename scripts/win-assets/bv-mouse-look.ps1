# Reads the mouse the two ways a mouse-look game does and reports what it saw. No install; Windows PowerShell 5.1.
#   raw:      Raw Input (WM_INPUT) relative counts; absolute raw events are counted apart, a game may ignore or misread them.
#   recenter: the pointer's distance from the window's middle at each WM_MOUSEMOVE, then SetCursorPos back to the middle.
#   keys:     Raw Input key downs, repeats and ups, those without a scan code, and the most keys and buttons held at once.
#             pressed_now lists what Windows itself still holds down (virtual-key codes in hex; 1, 2 and 4 are mouse buttons).
# F5 starts again from zero, Esc or the time limit ends. The result is one JSON line, also written to
# -OutFile (the Desktop by default), whose path is printed.
param([int]$Seconds = 120, [string]$OutFile = '')
if (-not $OutFile) {
    $folder = [Environment]::GetFolderPath('Desktop')
    if (-not $folder) { $folder = [IO.Path]::GetTempPath() }
    $OutFile = Join-Path $folder 'mouse-look.json'
}
$ErrorActionPreference = 'Stop'
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public class BvMouseLook : Form {
    [StructLayout(LayoutKind.Sequential)] struct Device { public ushort Page, Usage; public uint Flags; public IntPtr Window; }
    [StructLayout(LayoutKind.Sequential)] struct Place { public int X, Y; }
    [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterRawInputDevices(Device[] devices, uint count, uint size);
    [DllImport("user32.dll")] static extern uint GetRawInputData(IntPtr input, uint command, byte[] data, ref uint size, uint header);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out Place place);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool SystemParametersInfoW(uint action, uint size, int[] value, uint update);

    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int key);

    readonly List<int> held = new List<int>();
    int keyDowns, keyRepeats, keyUps, keysWithoutScan, mostHeld;
    long movesWhileHeld;
    string pressed = "";
    long rawEvents, rawX, rawY, absoluteEvents, injectedEvents, lookMoves, lookX, lookY, wheel, tilt;
    int downs, ups, focusLosses, largest;
    readonly int seconds, speed, acceleration;
    readonly DateTime started = DateTime.UtcNow;
    readonly Timer timer = new Timer();
    readonly Font font = new Font("Consolas", 16);
    bool foreground;

    public static string Run(int seconds) {
        SetProcessDPIAware();
        using (BvMouseLook window = new BvMouseLook(seconds)) {
            Application.Run(window);
            return window.Report();
        }
    }

    BvMouseLook(int limit) {
        seconds = limit;
        int[] value = new int[3];
        SystemParametersInfoW(0x70, 0, value, 0); // SPI_GETMOUSESPEED, 10 is 1:1
        speed = value[0];
        value = new int[3];
        SystemParametersInfoW(3, 0, value, 0); // SPI_GETMOUSE, the third is "Enhance pointer precision"
        acceleration = value[2];
        Text = "BridgeVM mouse look";
        FormBorderStyle = FormBorderStyle.None;
        WindowState = FormWindowState.Maximized;
        TopMost = true;
        KeyPreview = true;
        BackColor = Color.Black;
        DoubleBuffered = true;
        timer.Interval = 100;
        timer.Tick += delegate {
            foreground = GetForegroundWindow() == Handle;
            pressed = Pressed();
            Invalidate();
            if ((DateTime.UtcNow - started).TotalSeconds >= seconds) Close();
        };
    }

    Point Middle() { return PointToScreen(new Point(ClientSize.Width / 2, ClientSize.Height / 2)); }

    protected override void OnShown(EventArgs e) {
        base.OnShown(e);
        Device[] devices = new Device[2]; // mouse and keyboard
        devices[0].Page = 1; devices[0].Usage = 2; devices[0].Window = Handle;
        devices[1].Page = 1; devices[1].Usage = 6; devices[1].Window = Handle;
        if (!RegisterRawInputDevices(devices, 2, (uint)Marshal.SizeOf(typeof(Device))))
            throw new InvalidOperationException("RegisterRawInputDevices " + Marshal.GetLastWin32Error());
        SetForegroundWindow(Handle);
        Point middle = Middle();
        SetCursorPos(middle.X, middle.Y);
        Cursor.Hide();
        timer.Start();
    }

    // Drawn, not a label: a child window would take the mouse moves that land on it.
    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        e.Graphics.DrawString(Report().Replace(",\"", "\n\"") + "\n\nF5: from zero   Esc: finish", font, Brushes.White, 20, 20);
    }

    protected override void OnDeactivate(EventArgs e) { base.OnDeactivate(e); focusLosses++; }

    protected override void OnKeyDown(KeyEventArgs e) {
        base.OnKeyDown(e);
        if (e.KeyCode == Keys.Escape) Close();
        if (e.KeyCode != Keys.F5) return;
        rawEvents = rawX = rawY = absoluteEvents = injectedEvents = lookMoves = lookX = lookY = wheel = tilt = 0;
        downs = ups = focusLosses = largest = 0;
        keyDowns = keyRepeats = keyUps = keysWithoutScan = mostHeld = 0;
        movesWhileHeld = 0;
        held.Clear();
        Point middle = Middle();
        SetCursorPos(middle.X, middle.Y);
    }

    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x00FF) Raw(m.LParam);
        if (m.Msg == 0x0200 && GetForegroundWindow() == Handle) Look();
        base.WndProc(ref m);
    }

    void Look() {
        Place at;
        Point middle = Middle();
        if (!GetCursorPos(out at) || (at.X == middle.X && at.Y == middle.Y)) return;
        lookMoves++;
        lookX += at.X - middle.X; lookY += at.Y - middle.Y;
        largest = Math.Max(largest, Math.Max(Math.Abs(at.X - middle.X), Math.Abs(at.Y - middle.Y)));
        SetCursorPos(middle.X, middle.Y);
    }

    // RAWINPUTHEADER is 24 bytes in a 64-bit process (hDevice at 8); RAWMOUSE follows it.
    void Raw(IntPtr input) {
        byte[] data = new byte[64];
        uint size = (uint)data.Length;
        uint read = GetRawInputData(input, 0x10000003, data, ref size, 24);
        if (read == 0xFFFFFFFF) return;
        if (read >= 40 && BitConverter.ToInt32(data, 0) == 1) { Key(data); return; }
        if (read < 48 || BitConverter.ToInt32(data, 0) != 0) return;
        rawEvents++;
        if (BitConverter.ToInt64(data, 8) == 0) injectedEvents++; // SendInput has no device
        ushort buttons = BitConverter.ToUInt16(data, 28);
        short turn = BitConverter.ToInt16(data, 30);
        for (int bit = 0; bit < 10; bit++)
            if ((buttons & (1 << bit)) != 0) { if (bit % 2 == 0) downs++; else ups++; Hold(-1 - bit / 2, bit % 2 == 0); }
        if ((buttons & 0x0400) != 0) wheel += turn;
        if ((buttons & 0x0800) != 0) tilt += turn;
        if ((BitConverter.ToUInt16(data, 24) & 1) != 0) { absoluteEvents++; return; }
        if (held.Count > 0 && (BitConverter.ToInt32(data, 36) != 0 || BitConverter.ToInt32(data, 40) != 0)) movesWhileHeld++;
        rawX += BitConverter.ToInt32(data, 36);
        rawY += BitConverter.ToInt32(data, 40);
    }

    // RAWKEYBOARD: MakeCode at 24, Flags at 26 (1 is up), VKey at 30.
    void Key(byte[] data) {
        int key = BitConverter.ToUInt16(data, 30);
        if (key == 0x1B || key == 0x74) return; // Esc and F5 are this program's own
        if (BitConverter.ToUInt16(data, 24) == 0) keysWithoutScan++;
        bool up = (BitConverter.ToUInt16(data, 26) & 1) != 0;
        if (up) keyUps++; else if (held.Contains(key)) keyRepeats++; else keyDowns++;
        Hold(key, !up);
    }

    void Hold(int what, bool down) {
        if (!down) held.Remove(what); else if (!held.Contains(what)) held.Add(what);
        mostHeld = Math.Max(mostHeld, held.Count);
    }

    static string Pressed() {
        List<string> keys = new List<string>();
        for (int key = 1; key < 255; key++)
            if (key != 0x1B && key != 0x74 && (GetAsyncKeyState(key) & 0x8000) != 0) keys.Add(key.ToString("X2"));
        return String.Join(" ", keys.ToArray());
    }

    string Report() {
        return "{\"raw_dx\":" + rawX + ",\"raw_dy\":" + rawY + ",\"raw_events\":" + rawEvents +
            ",\"raw_absolute_events\":" + absoluteEvents + ",\"raw_injected_events\":" + injectedEvents +
            ",\"recenter_dx\":" + lookX + ",\"recenter_dy\":" + lookY + ",\"recenter_moves\":" + lookMoves +
            ",\"recenter_largest_step\":" + largest + ",\"button_downs\":" + downs + ",\"button_ups\":" + ups +
            ",\"key_downs\":" + keyDowns + ",\"key_repeats\":" + keyRepeats + ",\"key_ups\":" + keyUps +
            ",\"keys_without_scan\":" + keysWithoutScan + ",\"most_held\":" + mostHeld +
            ",\"moves_while_held\":" + movesWhileHeld + ",\"held_now\":" + held.Count + ",\"pressed_now\":\"" + pressed + "\"" +
            ",\"wheel\":" + wheel + ",\"tilt\":" + tilt + ",\"focus_losses\":" + focusLosses +
            ",\"foreground\":" + (foreground ? "true" : "false") +
            ",\"pointer_speed\":" + speed + ",\"pointer_acceleration\":" + acceleration + "}";
    }
}
'@
$result = [BvMouseLook]::Run($Seconds)
Write-Output $result
[IO.File]::WriteAllText($OutFile, $result + "`r`n")
Write-Output "Written to $OutFile"
