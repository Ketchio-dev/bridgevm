using System;
using System.Collections.Generic;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
namespace BridgeVM {
    public static partial class BvUnicodeInput {
        public static Input[] BuildPointer(string command) {
            return BuildPointer(command, null);
        }

        // A screenshot place is legal only on a whole, unmodified move or click. Keep it out of the
        // recursive parser for 2/, scroll and modifiers. InsertPointer rebuilds just before sending.
        public static Func<int[]> PrimaryScreen = SecondDisplay.CurrentPrimary;
        // Bound by the guest to the same physical frame and hit-test code as WINLIST.
        public static Func<string, int, int, bool> WindowHit;
        private static Input[] BuildPointer(string command, List<string> actions) {
            if (String.IsNullOrEmpty(command) || command.Length > 96) throw new ArgumentException("pointer-input-length");
            string target = null;
            int at = command.IndexOf('@');
            if (at > 0 && command.IndexOf('/') >= 0 && command.IndexOf('/') < at) {
                target = command.Substring(at + 1);
                command = command.Substring(0, at);
            }
            if (command.Length > 64) throw new ArgumentException("pointer-input-length");
            if (command.IndexOf('/') < 0) return BuildAction(command, actions);
            Match frame = Regex.Match(command, @"\A(move|click|doubleclick|rightclick|middleclick|drag):([1-9][0-9]{0,4})x([1-9][0-9]{0,4})/([0-9]+x[0-9]+(?:,[0-9]+x[0-9]+)?)\z");
            if (!frame.Success && target != null) throw new ArgumentException("pointer-input-format");
            if (!frame.Success) return BuildAction(command, actions);
            Input[] inputs = frame.Groups[1].Value == "drag" ? BuildDrag(frame.Groups[4].Value) :
                BuildAction(frame.Groups[1].Value + ":" + frame.Groups[4].Value, actions);
            int width = Int32.Parse(frame.Groups[2].Value, CultureInfo.InvariantCulture);
            int height = Int32.Parse(frame.Groups[3].Value, CultureInfo.InvariantCulture);
            int[] screen = PrimaryScreen();
            if (screen == null || screen[0] != 1 || screen[1] != width || screen[2] != height)
                throw new ArgumentException("pointer-input-display");
            if (target != null) {
                MouseInput mouse = inputs[0].Data.Mouse;
                int x = (int)((long)mouse.X * width / 65536);
                int y = (int)((long)mouse.Y * height / 65536);
                if (WindowHit == null || !WindowHit(target, x, y)) throw new ArgumentException("pointer-input-window");
            }
            return inputs;
        }

        // `actions`: the key actions held now (HeldActions, bvagent-key-input.cs). A modifier one of them needs is
        // pressed again after the pointer events instead of released, as a key's `up:` does, so Ctrl-scrolling keeps
        // a held Ctrl+Left's Ctrl down and the action keeps its event count.
        private static Input[] BuildAction(string command, List<string> actions) {
            // `2/` in front of the place (press:2/<x>x<y>, scroll:1@2/<x>x<y>): on the second display.
            Match second = Regex.Match(command, @"\A[a-z]+:([-0-9,]+@)?(2/)[0-9]+x");
            if (second.Success) {
                if (command.StartsWith("doubleclick:", StringComparison.Ordinal)) throw new ArgumentException("pointer-input-display");
                int[] at = SecondPlace();
                if (at == null) throw new ArgumentException("pointer-input-display");
                return OnDisplay(BuildAction(command.Remove(second.Groups[2].Index, 2), actions), at);
            }
            // `here` as the place (press:here, scrollunits:120,0@here:c): a button or the wheel without a position, for a
            // captured mouse. A position would move the pointer, and a mouse-look game would turn at every click.
            Match here = Regex.Match(command, @"\A(?!move:)[a-z]+:(?:[-0-9,]+@)?(here)(?::[wcas]+)?\z");
            if (here.Success) {
                List<Input> still = new List<Input>();
                foreach (Input built in BuildAction(command.Remove(here.Groups[1].Index, 4).Insert(here.Groups[1].Index, "0x0"), actions)) {
                    Input input = built;
                    if (input.Type == 0) {
                        input.Data.Mouse.X = 0; input.Data.Mouse.Y = 0;
                        input.Data.Mouse.Flags &= ~0x8001u;
                        if (input.Data.Mouse.Flags == 0) continue;
                    }
                    still.Add(input);
                }
                return still.ToArray();
            }
            string[] fields = command.Split(':');
            if (fields.Length == 3) {
                if (fields[0] == "doubleclick") throw new ArgumentException("pointer-input-modifiers");
                // Modifiers held for this one action: w Win, c Ctrl, a Alt, s Shift, each at most once and in the
                // key builder's order. They go down before the pointer events and up after them in reverse, in
                // the same batch, so nothing interleaves and the guest keeps none down that no held key needs.
                List<ushort> held = new List<ushort>();
                int next = 0;
                foreach (char name in fields[2]) {
                    int index = "wcas".IndexOf(name, next);
                    if (index < 0) throw new ArgumentException("pointer-input-modifiers");
                    held.Add(ModifierKeys[index]);
                    next = index + 1;
                }
                if (held.Count == 0) throw new ArgumentException("pointer-input-modifiers");
                List<Input> inputs = new List<Input>();
                foreach (ushort key in held) inputs.Add(KeyEvent(key, false, key == 0x5B));
                inputs.AddRange(BuildAction(fields[0] + ":" + fields[1], null));
                List<ushort> kept = HeldModifiers(actions, null);
                for (int i = held.Count - 1; i >= 0; i--) inputs.Add(KeyEvent(held[i], !kept.Contains(held[i]), held[i] == 0x5B));
                return inputs.ToArray();
            }
            if (fields.Length != 2) throw new ArgumentException("pointer-input-format");
            if (fields[0] == "wheel" || fields[0] == "scroll") {
                bool scroll = fields[0] == "scroll";
                string[] parts = fields[1].Split('@');
                int ticks;
                if (parts.Length != (scroll ? 2 : 1) ||
                    !Regex.IsMatch(parts[0], @"\A-?[1-9][0-9]{0,2}\z") ||
                    !Int32.TryParse(parts[0], NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out ticks) ||
                    ticks < (scroll ? -128 : -127) || ticks > 127) throw new ArgumentException("pointer-input-wheel");
                Input wheel = Wheel(0x0800, ticks * 120);
                return scroll ? new Input[] { BuildAction("move:" + parts[1], null)[0], wheel } : new Input[] { wheel };
            }
            if (fields[0] == "scrollunits") {
                // Raw signed wheel units (WHEEL_DELTA 120 = one notch): vertical > 0 scrolls up, horizontal > 0 right.
                Match units = Regex.Match(fields[1], @"\A(0|-?[1-9][0-9]{0,3}),(0|-?[1-9][0-9]{0,3})@([0-9]{1,5}x[0-9]{1,5})\z");
                int vertical, horizontal;
                if (!units.Success ||
                    !Int32.TryParse(units.Groups[1].Value, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out vertical) ||
                    !Int32.TryParse(units.Groups[2].Value, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out horizontal) ||
                    vertical < -1200 || vertical > 1200 || horizontal < -1200 || horizontal > 1200 ||
                    (vertical == 0 && horizontal == 0)) throw new ArgumentException("pointer-input-scroll-units");
                Input move = BuildAction("move:" + units.Groups[3].Value, null)[0];
                if (horizontal == 0) return new Input[] { move, Wheel(0x0800, vertical) };
                if (vertical == 0) return new Input[] { move, Wheel(0x1000, horizontal) };
                return new Input[] { move, Wheel(0x0800, vertical), Wheel(0x1000, horizontal) };
            }
            int x, y;
            if (fields[0] == "moveby") {
                // Relative mouse counts, right and down positive: raw input sees them as they are, the pointer after
                // Windows' own speed and acceleration.
                Match by = Regex.Match(fields[1], @"\A(0|-?[1-9][0-9]{0,4}),(0|-?[1-9][0-9]{0,4})\z");
                if (!by.Success) throw new ArgumentException("pointer-input-relative");
                x = Int32.Parse(by.Groups[1].Value, CultureInfo.InvariantCulture);
                y = Int32.Parse(by.Groups[2].Value, CultureInfo.InvariantCulture);
                if (Math.Abs(x) > 32767 || Math.Abs(y) > 32767 || (x == 0 && y == 0)) throw new ArgumentException("pointer-input-relative");
                return new Input[] { MouseEvent(x, y, 0x0001) };
            }
            string[] point = fields[1].Split('x');
            if (point.Length != 2 || !Coordinate(point[0], out x) || !Coordinate(point[1], out y))
                throw new ArgumentException("pointer-input-coordinate");
            uint down, up;
            switch (fields[0]) {
                case "move": return new Input[] { MouseEvent(x, y, 0x8001) };
                case "press": return new Input[] { MouseEvent(x, y, 0x8003) };
                case "release": return new Input[] { MouseEvent(x, y, 0x8005) };
                // Every button this builder presses: left, right and middle up.
                case "releaseall": return new Input[] { MouseEvent(x, y, 0x8055) };
                case "rightpress": return new Input[] { MouseEvent(x, y, 0x8009) };
                case "rightrelease": return new Input[] { MouseEvent(x, y, 0x8011) };
                case "middlepress": return new Input[] { MouseEvent(x, y, 0x8021) };
                case "middlerelease": return new Input[] { MouseEvent(x, y, 0x8041) };
                // A mouse's back and forward buttons. releaseall leaves them: a browser goes back at the release.
                case "backpress": return new Input[] { XButton(x, y, 0x8081, 1) };
                case "backrelease": return new Input[] { XButton(x, y, 0x8101, 1) };
                case "forwardpress": return new Input[] { XButton(x, y, 0x8081, 2) };
                case "forwardrelease": return new Input[] { XButton(x, y, 0x8101, 2) };
                case "doubleclick":
                    // One SendInput batch; the application decides whether this is a double-click.
                    Input press = MouseEvent(x, y, 0x8003), release = MouseEvent(x, y, 0x8005);
                    return new Input[] { press, release, press, release };
                case "click": down = 0x8003; up = 0x8005; break;
                case "rightclick": down = 0x8009; up = 0x8011; break;
                case "middleclick": down = 0x8021; up = 0x8041; break;
                default: throw new ArgumentException("unsupported-pointer-input");
            }
            return new Input[] { MouseEvent(x, y, down), MouseEvent(x, y, up) };
        }
        // The second display's x, y, width, height and the whole desktop's, in pixels; a test puts its own here.
        public static Func<int[]> SecondPlace = SecondDisplay.Place;
        // MOUSEEVENTF_VIRTUALDESK 0x4000: 0-65535 spans every display instead of the primary one.
        private static Input[] OnDisplay(Input[] inputs, int[] at) {
            for (int i = 0; i < inputs.Length; i++) {
                if (inputs[i].Type != 0 || (inputs[i].Data.Mouse.Flags & 0x8000) == 0) continue;
                inputs[i].Data.Mouse.X = Spanned(inputs[i].Data.Mouse.X, at[0] - at[4], at[2], at[6]);
                inputs[i].Data.Mouse.Y = Spanned(inputs[i].Data.Mouse.Y, at[1] - at[5], at[3], at[7]);
                inputs[i].Data.Mouse.Flags |= 0x4000;
            }
            return inputs;
        }
        // The middle of that pixel: at its edge Windows lands one short.
        private static int Spanned(int value, int start, int size, int desktop) {
            long pixel = start + (long)value * (size - 1) / 65535;
            // Windows puts the first column beside the primary display on that display.
            if (pixel == start && start > 0) pixel++;
            return (int)((2 * pixel + 1) * 32768 / desktop);
        }
        private static bool Coordinate(string value, out int normalized) {
            normalized = 0;
            int coordinate;
            if (!Regex.IsMatch(value, @"\A(?:0|[1-9][0-9]{0,4})\z") ||
                !Int32.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out coordinate) ||
                coordinate > 32767) return false;
            normalized = (int)(((long)coordinate * 65535 + 16383) / 32767);
            return true;
        }
        public static uint InsertPointer(string command) { return InsertPointer(command, InsertEvents); }
        public static uint InsertPointer(string command, Sender send) {
            Input[] inputs = BuildPointer(command, HeldActions);
            if (command.StartsWith("drag:", StringComparison.Ordinal)) return InsertDrag(inputs, send);
            uint inserted = send(inputs);
            RequireComplete(inserted, (uint)inputs.Length);
            string verb = command.Substring(0, command.IndexOf(':'));
            if (verb == "releaseall") HeldButtons.RemoveAll(delegate(string held) { return held[0] != 'b' && held[0] != 'f'; });
            HeldButtons.Remove(verb.Replace("click", "release"));
            if (verb.EndsWith("press", StringComparison.Ordinal)) {
                string release = verb.Replace("press", "release");
                if (!HeldButtons.Contains(release)) HeldButtons.Add(release);
            }
            return inserted;
        }
        // The releases of the buttons that presses hold now, for ReleaseHeld (bvagent-key-input.cs).
        private static readonly List<string> HeldButtons = new List<string>();
        // `<x>x<y>,<x>x<y>`: a left press, twelve moves in a straight line, the last one at the end, and the release there.
        // Only BuildPointer's screenshot form reaches Windows; INPUTCAPS builds one without sending it.
        public static Input[] BuildDrag(string places) {
            string[] ends = places.Split(',');
            if (ends.Length != 2 || ends[0] == ends[1]) throw new ArgumentException("pointer-input-drag");
            MouseInput from = BuildAction("move:" + ends[0], null)[0].Data.Mouse, to = BuildAction("move:" + ends[1], null)[0].Data.Mouse;
            Input[] inputs = new Input[14];
            inputs[0] = MouseEvent(from.X, from.Y, 0x8003);
            for (int i = 1; i <= 12; i++)
                inputs[i] = MouseEvent(from.X + (to.X - from.X) * i / 12, from.Y + (to.Y - from.Y) * i / 12, 0x8001);
            inputs[13] = MouseEvent(to.X, to.Y, 0x8005);
            return inputs;
        }
        // A contract test puts its own here.
        public static Action<int> DragWait = System.Threading.Thread.Sleep;
        // One batch isn't enough: Windows keeps only the newest unread mouse move, and an app that asks for the
        // button or the pointer's place would find the drag already over. So each event goes alone, with time to be
        // read. No move goes later than 1.5 s after the press; a drag that fails or stalls ends where the pointer is.
        private static uint InsertDrag(Input[] inputs, Sender send) {
            System.Diagnostics.Stopwatch held = System.Diagnostics.Stopwatch.StartNew();
            RequireComplete(send(new Input[] { inputs[0] }), 1);
            bool complete = false;
            try {
                DragWait(50);
                for (int i = 1; i <= 12; i++) {
                    if (held.ElapsedMilliseconds > 1500) throw new TimeoutException();
                    RequireComplete(send(new Input[] { inputs[i] }), 1);
                    DragWait(i < 12 ? 15 : 100);
                }
                complete = true;
            } catch (Exception) { }
            // Releasing twice adds no click, so only this is repeated. LEFTUP 4 alone lifts the button without a move.
            Input release = complete ? inputs[13] : MouseEvent(0, 0, 4);
            for (int attempt = 0; attempt < 3; attempt++) {
                try {
                    if (send(new Input[] { release }) == 1) {
                        if (!complete) break;
                        return (uint)inputs.Length;
                    }
                } catch (Exception) { }
                if (attempt == 2) throw new InvalidOperationException("pointer-drag-held");
                release = MouseEvent(0, 0, 4);
                DragWait(15);
            }
            throw new InvalidOperationException("pointer-drag-incomplete");
        }
        // MOUSEEVENTF_XDOWN 0x80 and XUP 0x100 name their button in mouseData: XBUTTON1 (back) 1, XBUTTON2 (forward) 2.
        private static Input XButton(int x, int y, uint flags, uint button) {
            Input input = MouseEvent(x, y, flags);
            input.Data.Mouse.MouseData = button;
            return input;
        }
        private static Input Wheel(uint flags, int units) {
            Input wheel = MouseEvent(0, 0, flags);
            wheel.Data.Mouse.MouseData = unchecked((uint)units);
            return wheel;
        }
        private static Input MouseEvent(int x, int y, uint flags) {
            Input input = new Input();
            input.Type = 0;
            input.Data.Mouse.X = x; input.Data.Mouse.Y = y;
            input.Data.Mouse.Flags = flags;
            return input;
        }
    }

    // The second virtio-gpu's monitor, by its EDID (BVM0002, virtio_gpu/display/edid.rs). DISPLAY_DEVICEW is 840
    // bytes (name at 4, StateFlags 324, DeviceID 328), DEVMODEW 220 (position 76/80, width/height 172/176).
    public static class SecondDisplay {
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplayDevicesW(string device, int index, byte[] found, int flags);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettingsW(string device, int index, byte[] mode);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsExW(string device, byte[] mode, IntPtr window, int flags, IntPtr param);
        [DllImport("user32.dll")] static extern int QueryDisplayConfig(int flags, ref int paths, byte[] path, ref int modes, byte[] mode, IntPtr topology);
        [DllImport("user32.dll")] static extern int SetDisplayConfig(int paths, byte[] path, int modes, byte[] mode, int flags);
        [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
        [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
        [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(byte[] request);
        [DllImport("user32.dll")] static extern int DisplayConfigSetDeviceInfo(byte[] request);
        static string name;
        static int found;

        static byte[] Device(string device, int index) {
            byte[] result = new byte[840];
            result[0] = 0x48; result[1] = 0x03;
            return EnumDisplayDevicesW(device, index, result, 0) ? result : null;
        }
        static string Text(byte[] bytes, int offset, int length) {
            return System.Text.Encoding.Unicode.GetString(bytes, offset, length).Split((char)0)[0];
        }
        static byte[] Mode(string device, int index) {
            byte[] mode = new byte[220];
            mode[68] = 220;
            return EnumDisplaySettingsW(device, index, mode) ? mode : null;
        }
        // \\.\DISPLAYn, looked up again after a second: a pointer move should not walk the devices each time.
        static string Name() {
            if (name != null && unchecked(Environment.TickCount - found) < 1000) return name;
            name = null;
            byte[] adapter;
            for (int i = 0; name == null && (adapter = Device(null, i)) != null; i++) {
                byte[] monitor = Device(Text(adapter, 4, 64), 0);
                if (monitor != null && Text(monitor, 328, 256).Contains("BVM0002")) name = Text(adapter, 4, 64);
            }
            found = Environment.TickCount;
            return name;
        }
        // QDC_ONLY_ACTIVE_PATHS: space for one active path and its source and target modes. A second
        // output (even a clone) won't fit. EnumDisplaySettingsW(null, ENUM_CURRENT_SETTINGS) gives
        // primary pixels, not DPI-scaled bounds or the virtual desktop. Never use Name()'s cache here.
        public static int[] CurrentPrimary() {
            int paths = 1, modes = 2;
            if (QueryDisplayConfig(2, ref paths, new byte[72], ref modes, new byte[128], IntPtr.Zero) != 0) return null;
            byte[] mode = Mode(null, -1);
            return new int[] { paths, Side(mode, 172), Side(mode, 176) };
        }
        // Attached to the desktop or not.
        public static bool Present() { return Name() != null; }
        public static int[] Place() {
            string device = Name();
            byte[] mode = device == null ? null : Mode(device, -1);
            if (mode == null || BitConverter.ToInt32(mode, 172) == 0) return null;
            // SM_XVIRTUALSCREEN 76, Y 77, CX 78, CY 79: in the mode's pixels only per monitor aware (-4). At 200 % Windows
            // told the agent half of them, and the pointer stopped at the first display's edge.
            IntPtr was = SetThreadDpiAwarenessContext(new IntPtr(-4));
            int[] place = { BitConverter.ToInt32(mode, 76), BitConverter.ToInt32(mode, 80), BitConverter.ToInt32(mode, 172), BitConverter.ToInt32(mode, 176),
                GetSystemMetrics(76), GetSystemMetrics(77), GetSystemMetrics(78), GetSystemMetrics(79) };
            SetThreadDpiAwarenessContext(was);
            return place;
        }
        static int Side(byte[] mode, int offset) { return mode == null ? 0 : BitConverter.ToInt32(mode, offset); }
        static string Size(string device) {
            byte[] mode = Mode(device, -1);
            return Side(mode, 172) + "x" + Side(mode, 176);
        }
        static void Put(byte[] mode, int offset, int value) { BitConverter.GetBytes(value).CopyTo(mode, offset); }

        // DISPLAYMODE while there is a second display. The first one becomes the primary at 0,0 with the second on
        // its right, and any other (Windows' basic display) leaves the desktop; once so, only the size changes and
        // the second stays where the user puts it.
        public static string SetFirstMode(int width, int height) {
            string second = Name(), first = null, primary = "none";
            List<string> others = new List<string>();
            byte[] adapter;
            for (int i = 0; (adapter = Device(null, i)) != null; i++) {
                string device = Text(adapter, 4, 64);
                int flags = BitConverter.ToInt32(adapter, 324);
                if ((flags & 4) != 0) primary = device;
                if (device == second) continue;
                if (first == null && Text(adapter, 328, 256).Contains("VEN_1AF4&DEV_1050")) first = device;
                else if ((flags & 1) != 0) others.Add(device);
            }
            if (first == null) return "BVDISPLAY target=" + width + "x" + height + " virtio=none result=none";
            string before = Size(first), layout = "none";
            byte[] mode = Mode(first, -1), place = Mode(second, -1);
            if (mode != null && place != null && (others.Count > 0 || primary != first)) {
                Put(mode, 72, 0x20); Put(mode, 76, 0); Put(mode, 80, 0);
                Put(place, 72, 0x20); Put(place, 76, Side(mode, 172)); Put(place, 80, 0);
                // UPDATEREGISTRY | NORESET, with SET_PRIMARY for the first; the last call applies them together.
                layout = "" + ChangeDisplaySettingsExW(first, mode, IntPtr.Zero, 0x10000011, IntPtr.Zero);
                layout += "/" + ChangeDisplaySettingsExW(second, place, IntPtr.Zero, 0x10000001, IntPtr.Zero);
                foreach (string other in others) {
                    byte[] none = new byte[220];
                    none[68] = 220; Put(none, 72, 0x180020);
                    ChangeDisplaySettingsExW(other, none, IntPtr.Zero, 0x10000001, IntPtr.Zero);
                }
                layout += "/" + ChangeDisplaySettingsExW(null, null, IntPtr.Zero, 0, IntPtr.Zero);
            }
            string result = SetSize(first, width, height, second);
            return "BVDISPLAY target=" + width + "x" + height + " virtio=found before=" + before + " after=" + Size(first) +
                " primary=" + first + " layout=" + layout + " second=" + second + " result=" + result;
        }
        // Older Guest Tools, or Windows' own settings, can have left the display off the desktop. Extending to every
        // display puts it back (SDC_APPLY | SDC_TOPOLOGY_EXTEND), and then SetFirstMode has the layout to put right.
        static void Attach(string second) {
            byte[] adapter, was = null;
            for (int i = 0; was == null && (adapter = Device(null, i)) != null; i++)
                if (Text(adapter, 4, 64) != second && Text(adapter, 328, 256).Contains("VEN_1AF4&DEV_1050")) was = Mode(Text(adapter, 4, 64), -1);
            if (SetDisplayConfig(0, null, 0, null, 0x84) == 0 && Side(was, 172) != 0) SetFirstMode(Side(was, 172), Side(was, 176));
        }
        public static string SetMode(int width, int height) {
            if (Present() && Place() == null) Attach(Name());
            string result = SetSize(Name(), width, height, null);
            int[] at = Place();
            return "BVDISPLAY2 target=" + width + "x" + height + " result=" + result + " at=" +
                (at == null ? "none" : at[0] + "," + at[1] + "," + at[2] + "x" + at[3]);
        }
        static readonly int[] Scales = { 100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500 };
        // A DISPLAYCONFIG_DEVICE_INFO_HEADER: type, size, then the source's adapter and id.
        static byte[] Request(int type, int size, byte[] source) {
            byte[] request = new byte[size];
            Put(request, 0, type); Put(request, 4, size); source.CopyTo(request, 8);
            return request;
        }
        // Windows' scale of the second display, or of the first: DISPLAYSCALE's own search (bvagent.ps1) takes the first
        // virtio-gpu it meets, which can be either. The scale calls are the ones it makes: -3 reads the least, current
        // and greatest step from the recommended scale, -4 sets one.
        public static string SetScale(bool ofSecond, int percent) {
            string second = Name(), line = (ofSecond ? "BVDPI2" : "BVDPI") + " target=" + percent;
            int paths = 16, modes = 32;
            byte[] path = new byte[paths * 72], all = new byte[modes * 64], source = new byte[12];
            if (QueryDisplayConfig(2, ref paths, path, ref modes, all, IntPtr.Zero) != 0) paths = 0;
            for (int i = 0; i < paths; i++) {
                Array.Copy(path, i * 72, source, 0, 12);
                byte[] named = Request(1, 84, source), adapter = Request(4, 276, source); // \\.\DISPLAYn; the device path
                if (DisplayConfigGetDeviceInfo(named) != 0 || (Text(named, 20, 64) == second) != ofSecond) continue;
                if (DisplayConfigGetDeviceInfo(adapter) != 0 || !Text(adapter, 20, 256).ToUpperInvariant().Contains("VEN_1AF4&DEV_1050")) continue;
                byte[] scale = Request(-3, 32, source);
                if (DisplayConfigGetDeviceInfo(scale) != 0) return line + " result=get_failed";
                int least = Side(scale, 20), step = Math.Min(Array.IndexOf(Scales, percent) + least, Side(scale, 28)), result = 0;
                if (step != Side(scale, 24)) {
                    byte[] change = Request(-4, 24, source);
                    Put(change, 20, step);
                    result = DisplayConfigSetDeviceInfo(change);
                }
                int after = DisplayConfigGetDeviceInfo(scale) == 0 ? Side(scale, 24) - least : -1;
                return line + " after=" + (after >= 0 && after < Scales.Length ? "" + Scales[after] : "none") + " result=" + result;
            }
            return line + " result=no_display";
        }
        // Until Windows lists the size, have it read the modes again, for up to 10 s. A display right of or below the
        // first one moves along with its edge: where the first one grew over it, Windows put it above.
        static string SetSize(string device, int width, int height, string beside) {
            string result = "none";
            DateTime end = DateTime.Now.AddSeconds(10);
            while (device != null) {
                byte[] mode, wanted = null;
                for (int i = 0; wanted == null && (mode = Mode(device, i)) != null; i++)
                    if (Side(mode, 172) == width && Side(mode, 176) == height) wanted = mode;
                if (wanted != null) Put(wanted, 72, 0x180000); // width and height; the position stays
                byte[] was = Mode(device, -1), place = beside == null ? null : Mode(beside, -1);
                if (wanted == null) result = "not_listed";
                else if (place == null || was == null) result = "" + ChangeDisplaySettingsExW(device, wanted, IntPtr.Zero, 1, IntPtr.Zero);
                else {
                    if (Side(place, 76) >= Side(was, 172)) Put(place, 76, Side(place, 76) + width - Side(was, 172));
                    else if (Side(place, 80) >= Side(was, 176)) Put(place, 80, Side(place, 80) + height - Side(was, 176));
                    Put(place, 72, 0x20);
                    // UPDATEREGISTRY | NORESET twice; the last call applies them together.
                    result = "" + ChangeDisplaySettingsExW(device, wanted, IntPtr.Zero, 0x10000001, IntPtr.Zero);
                    ChangeDisplaySettingsExW(beside, place, IntPtr.Zero, 0x10000001, IntPtr.Zero);
                    if (result == "0") result = "" + ChangeDisplaySettingsExW(null, null, IntPtr.Zero, 0, IntPtr.Zero);
                }
                if (result == "0" || DateTime.Now > end) break;
                int paths = 16, modes = 32;
                byte[] path = new byte[paths * 72], all = new byte[modes * 64];
                if (QueryDisplayConfig(2, ref paths, path, ref modes, all, IntPtr.Zero) == 0) SetDisplayConfig(paths, path, modes, all, 0x80 | 0x20 | 0x400 | 0x1000);
                System.Threading.Thread.Sleep(400);
            }
            return result;
        }
    }
}
