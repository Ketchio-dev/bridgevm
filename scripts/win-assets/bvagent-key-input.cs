namespace BridgeVM {
    using System;
    using System.Collections.Generic;
    using System.Runtime.InteropServices;

    public static partial class BvUnicodeInput {
        // One generic chord: win, ctrl, alt and shift, each at most once and in this order, then
        // one key; or a single modifier alone (a bare tap, such as the Windows key opening Start).
        private static readonly string[] ModifierNames = { "win", "ctrl", "alt", "shift" };
        private static readonly ushort[] ModifierKeys = { 0x5B, 0x11, 0x12, 0x10 };
        private static readonly Dictionary<string, ushort> NamedKeys = new Dictionary<string, ushort>(StringComparer.Ordinal) {
            { "backspace", 0x08 }, { "tab", 0x09 }, { "enter", 0x0D },
            { "esc", 0x1B }, { "escape", 0x1B }, { "space", 0x20 },
            { "pageup", 0x21 }, { "pagedown", 0x22 }, { "end", 0x23 }, { "home", 0x24 },
            { "left", 0x25 }, { "up", 0x26 }, { "right", 0x27 }, { "down", 0x28 },
            { "printscreen", 0x2C }, { "insert", 0x2D }, { "delete", 0x2E },
            { "f1", 0x70 }, { "f2", 0x71 }, { "f3", 0x72 }, { "f4", 0x73 },
            { "f5", 0x74 }, { "f6", 0x75 }, { "f7", 0x76 }, { "f8", 0x77 },
            { "f9", 0x78 }, { "f10", 0x79 }, { "f11", 0x7A }, { "f12", 0x7B }
        };
        // US-layout punctuation keys by name (VK_OEM_*).
        private static readonly Dictionary<string, ushort> PunctuationKeys = new Dictionary<string, ushort>(StringComparer.Ordinal) {
            { "minus", 0xBD }, { "equal", 0xBB }, { "lbracket", 0xDB }, { "rbracket", 0xDD }, { "backslash", 0xDC },
            { "semicolon", 0xBA }, { "quote", 0xDE }, { "grave", 0xC0 }, { "comma", 0xBC }, { "period", 0xBE }, { "slash", 0xBF }
        };

        // The actions `down:` halves hold now, this agent instance's (a restarted one holds nothing), at most six
        // like the host's. As in the VMM's HID report, a modifier stays down while a held action still needs it.
        private static readonly List<string> HeldActions = new List<string>();

        // Inserts the events and returns how many Windows took: SendInput (InsertEvents) or a contract test's stand-in.
        public delegate uint Sender(Input[] inputs);

        // `down:<key>` is the first half of a key's events (modifiers and key down) and `up:<key>` the second
        // (key and modifiers up, in reverse): a key held from the Mac's key-down to its key-up.
        public static Input[] BuildKey(string command) {
            return BuildKey(command, null);
        }

        // `held`: the actions held now. An `up:` presses a modifier another of them still needs again in place of its
        // release (a repeat, as a keyboard's typematic sends): up:ctrl+left leaves Ctrl down for a held ctrl+right, and
        // every half keeps the event count the host's receipt checks. A whole tap keeps them the same way (the host taps
        // when it cannot hold, e.g. a seventh key): ctrl+v under a held ctrl+left leaves Ctrl down.
        private static Input[] BuildKey(string command, List<string> held) {
            int phase = 0;
            if (command != null && command.StartsWith("down:", StringComparison.Ordinal)) { phase = 1; command = command.Substring(5); }
            else if (command != null && command.StartsWith("up:", StringComparison.Ordinal)) { phase = 2; command = command.Substring(3); }
            List<ushort> modifiers;
            bool extended;
            ushort code = ParseKey(command, phase != 0, out modifiers, out extended);
            List<ushort> kept = phase == 2 ? HeldModifiers(held, command) : phase == 0 ? HeldModifiers(held, null) : new List<ushort>();
            List<Input> inputs = new List<Input>();
            if (phase != 2) {
                foreach (ushort modifier in modifiers) { inputs.Add(KeyEvent(modifier, false, modifier == 0x5B)); }
                inputs.Add(KeyEvent(code, false, extended));
            }
            if (phase != 1) {
                inputs.Add(KeyEvent(code, !kept.Contains(code), extended));
                for (int i = modifiers.Count - 1; i >= 0; i--) { inputs.Add(KeyEvent(modifiers[i], !kept.Contains(modifiers[i]), modifiers[i] == 0x5B)); }
            }
            return inputs.ToArray();
        }

        // The modifier keys the held `actions` other than `except` need down (none for null).
        private static List<ushort> HeldModifiers(List<string> actions, string except) {
            List<ushort> kept = new List<ushort>();
            if (actions == null) { return kept; }
            foreach (string other in actions) {
                if (String.Equals(other, except, StringComparison.Ordinal)) { continue; }
                List<ushort> its;
                bool ignored;
                ushort key = ParseKey(other, true, out its, out ignored);
                kept.AddRange(its);
                if (Array.IndexOf(ModifierKeys, key) >= 0) { kept.Add(key); }
            }
            return kept;
        }

        // One generic chord's modifiers and key; anything else throws. `half`: a `down:` or `up:`, where a character
        // key may stand alone (down:w): a captured mouse's keyboard holds physical keys, for games.
        private static ushort ParseKey(string command, bool half, out List<ushort> modifiers, out bool extended) {
            if (String.IsNullOrEmpty(command) || command.Length > 32) {
                throw new ArgumentException("key-input-length");
            }
            string[] parts = command.Split('+');
            modifiers = new List<ushort>();
            int next = 0;
            for (int i = 0; i < parts.Length - 1; i++) {
                int index = next < ModifierNames.Length ? Array.IndexOf(ModifierNames, parts[i], next) : -1;
                if (index < 0) { throw new ArgumentException("unsupported-key-input"); }
                modifiers.Add(ModifierKeys[index]);
                next = index + 1;
            }
            string key = parts[parts.Length - 1];
            int bare = parts.Length == 1 ? Array.IndexOf(ModifierNames, key) : -1;
            ushort code;
            if (bare >= 0) {
                code = ModifierKeys[bare];
            } else if (!NamedKeys.TryGetValue(key, out code)) {
                // Otherwise a character key alone or with only Shift is text, which has its own path.
                bool chord = half && parts.Length == 1 || modifiers.Exists(delegate(ushort modifier) { return modifier != 0x10; });
                bool character = key.Length == 1 && (key[0] >= 'a' && key[0] <= 'z' || key[0] >= '0' && key[0] <= '9');
                if (character) { code = (ushort)Char.ToUpperInvariant(key[0]); }
                if (!chord || !character && !PunctuationKeys.TryGetValue(key, out code)) {
                    throw new ArgumentException("unsupported-key-input");
                }
            }
            // SendInput cannot raise the secure attention sequence; never type its keys into an application instead.
            if (code == 0x2E && modifiers.Contains(0x11) && modifiers.Contains(0x12)) {
                throw new ArgumentException("unsupported-key-input");
            }
            // Like the physical keys: the navigation block, Print Screen (E0 37), Insert, Delete and the Windows key.
            extended = (code >= 0x21 && code <= 0x28) || code == 0x2C || code == 0x2D || code == 0x2E || code == 0x5B;
            return code;
        }

        private static Input KeyEvent(ushort key, bool up, bool extended) {
            Input input = new Input();
            input.Type = 1;
            input.Data.Keyboard.VirtualKey = key;
            input.Data.Keyboard.Flags = (up ? 2u : 0u) | (extended ? 1u : 0u);
            return input;
        }

        public static uint InsertKey(string command) {
            return InsertKey(command, InsertEvents);
        }

        // A `down:` holds its action once Windows
        // took all of its events, a repeat holding it once; an `up:` forgets it whatever it inserts. An `up:` for an
        // action not held still releases it, but for what a held action needs: a restarted agent gets the releases of
        // the keys its predecessor pressed, which Windows still holds down.
        public static uint InsertKey(string command, Sender send) {
            Input[] inputs = BuildKey(command, HeldActions);
            if (command.StartsWith("up:", StringComparison.Ordinal)) { HeldActions.Remove(command.Substring(3)); }
            uint inserted = send(inputs);
            RequireComplete(inserted, (uint)inputs.Length);
            string action = command.StartsWith("down:", StringComparison.Ordinal) ? command.Substring(5) : null;
            if (action != null && !HeldActions.Contains(action) && HeldActions.Count < 6) { HeldActions.Add(action); }
            return inserted;
        }

        // For a host that knows of nothing held: a VM suspended or saved mid-game keeps these lists, and Windows' keys
        // and buttons down.
        public static void ReleaseHeld() { ReleaseHeld(InsertEvents); }

        public static void ReleaseHeld(Sender send) {
            while (HeldActions.Count > 0) {
                try { InsertKey("up:" + HeldActions[0], send); } catch (InvalidOperationException) { }
            }
            foreach (string release in HeldButtons.ToArray()) {
                HeldButtons.Remove(release);
                try { InsertPointer(release + ":here", send); } catch (InvalidOperationException) { }
            }
        }

        [DllImport("user32.dll")]
        private static extern uint MapVirtualKeyW(uint code, uint type);

        [DllImport("user32.dll")] static extern short VkKeyScanExW(char character, IntPtr layout);
        [DllImport("user32.dll")] static extern uint MapVirtualKeyExW(uint code, uint type, IntPtr layout);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern int ToUnicodeEx(uint key, uint scan, byte[] state, [Out] char[] typed, int size, uint flags, IntPtr layout);
        [DllImport("user32.dll")] static extern bool SystemParametersInfoW(uint action, uint size, ref IntPtr value, uint update);

        // What a US keyboard types from scan code 2 on, plain and with Shift.
        private const string UsPlain = "1234567890-=\0\0qwertyuiop[]\0\0asdfghjkl;'`\0\\zxcvbnm,./";
        private const string UsShift = "!@#$%^&*()_+\0\0QWERTYUIOP{}\0\0ASDFGHJKL:\"~\0|ZXCVBNM<>?";

        // The sign-in screen takes only a keyboard's keys, and the host knows only the US ones. This lists the ASCII
        // characters that sit elsewhere here, as " <character><-, or d for a dead key><key>": the key as the character a US
        // keyboard types with it, or as a chord's name (AltGr is Ctrl+Alt). A lone space: all as on a US keyboard.
        // `find` says how the layout types one: scan code, shift state (1 Shift, 2 Ctrl, 4 Alt) and 1 for a dead key,
        // which needs Space after it; or null.
        public static string DescribeKeyboard(Func<char, int[]> find) {
            System.Text.StringBuilder found = new System.Text.StringBuilder(" ");
            for (char character = '!'; character <= '~'; character++) {
                int[] place = find(character);
                if (place == null || (place[1] & ~7) != 0) continue;
                int modifiers = place[1] & 6;
                bool dead = place[2] != 0;
                if (modifiers != 0 && modifiers != 6) continue;
                bool shift = (place[1] & 1) != 0;
                int index = place[0] - 2;
                char us = index >= 0 && index < UsPlain.Length ? UsPlain[index] : '\0';
                string key;
                if (us != '\0' && modifiers == 0) {
                    key = (shift ? UsShift[index] : us).ToString();
                    if (key[0] == character && !dead) continue;
                } else {
                    if (us != '\0') {
                        int name = "-=[]\\;'`,./".IndexOf(us);
                        key = name < 0 ? us.ToString() : "minus equal lbracket rbracket backslash semicolon quote grave comma period slash".Split(' ')[name];
                    } else if (place[0] == 0x56) key = "isobackslash"; // left of Z on a European keyboard
                    else if (place[0] == 0x73) key = "ro"; // beside right Shift on a Japanese keyboard
                    else if (place[0] == 0x7D) key = "yen";
                    else continue;
                    key = (modifiers == 0 ? "" : "ctrl+alt+") + (shift ? "shift+" : "") + key;
                }
                if (found.Length > 1) found.Append(' ');
                found.Append(character).Append(dead ? 'd' : '-').Append(key);
            }
            return found.ToString();
        }

        // The keyboard of the sign-in screen, when it is certain: the system's first layout is the user's too. Else, and
        // for any failure, as if it were a US one.
        public static string SignInKeyboard() {
            try {
                IntPtr layout = IntPtr.Zero;
                string id = FirstLayout(Microsoft.Win32.Registry.CurrentUser, "");
                if (id == null || id != FirstLayout(Microsoft.Win32.Registry.Users, ".DEFAULT\\") ||
                    !SystemParametersInfoW(0x59, 0, ref layout, 0) || // SPI_GETDEFAULTINPUTLANG
                    ((uint)layout.ToInt64() & 0xFFFF) != (Convert.ToUInt32(id.Substring(0, 8), 16) & 0xFFFF)) return " ";
                return DescribeKeyboard(delegate(char character) {
                    short found = VkKeyScanExW(character, layout);
                    if (found == -1) return null;
                    uint key = (uint)found & 0xFF, scan = MapVirtualKeyExW(key, 0, layout);
                    int shift = (found >> 8) & 0xFF;
                    byte[] state = new byte[256];
                    if ((shift & 1) != 0) state[0x10] = 0x80;
                    if ((shift & 2) != 0) state[0x11] = 0x80;
                    if ((shift & 4) != 0) state[0x12] = 0x80;
                    // Flag 4: leave Windows' own dead-key state alone.
                    bool dead = ToUnicodeEx(key, scan, state, new char[8], 8, 4, layout) < 0;
                    return new int[] { (int)scan, shift, dead ? 1 : 0 };
                });
            } catch (Exception) { return " "; }
        }

        // "<Preload 1>=<its substitute>", such as 00000407= for German.
        private static string FirstLayout(Microsoft.Win32.RegistryKey root, string prefix) {
            using (Microsoft.Win32.RegistryKey preload = root.OpenSubKey(prefix + "Keyboard Layout\\Preload"))
            using (Microsoft.Win32.RegistryKey substitutes = root.OpenSubKey(prefix + "Keyboard Layout\\Substitutes")) {
                string first = preload == null ? null : preload.GetValue("1") as string;
                if (first == null || first.Length != 8) return null;
                return (first + "=" + (substitutes == null ? "" : substitutes.GetValue(first) as string)).ToLowerInvariant();
            }
        }

        private static uint InsertEvents(Input[] inputs) {
            if (Environment.OSVersion.Platform != PlatformID.Win32NT || IntPtr.Size != 8) {
                throw new PlatformNotSupportedException("guest-input-requires-win64");
            }
            int size = Marshal.SizeOf(typeof(Input));
            if (size != 40) { throw new InvalidOperationException("guest-input-layout"); }
            // Games read the scan code a real key would send (MAPVK_VK_TO_VSC). Typed text has no virtual key.
            for (int i = 0; i < inputs.Length; i++) {
                if (inputs[i].Type == 1 && inputs[i].Data.Keyboard.VirtualKey != 0)
                    inputs[i].Data.Keyboard.Scan = (ushort)MapVirtualKeyW(inputs[i].Data.Keyboard.VirtualKey, 0);
            }
            uint inserted = SendInput((uint)inputs.Length, inputs, size);
            RequireComplete(inserted, (uint)inputs.Length);
            return inserted;
        }
    }
}
