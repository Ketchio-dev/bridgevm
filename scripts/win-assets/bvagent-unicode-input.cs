using System;
using System.Runtime.InteropServices;

namespace BridgeVM {
    // Keep this type separate from the resident channel's P/Invoke declarations.
    // A successful return means stream insertion, NOT application consumption.
    public static partial class BvUnicodeInput {
        public const int MaximumCodeUnits = 65536;

        [StructLayout(LayoutKind.Sequential)]
        public struct KeyboardInput {
            public ushort VirtualKey;
            public ushort Scan;
            public uint Flags;
            public uint Time;
            public UIntPtr ExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct MouseInput {
            public int X;
            public int Y;
            public uint MouseData;
            public uint Flags;
            public uint Time;
            public UIntPtr ExtraInfo;
        }

        [StructLayout(LayoutKind.Explicit)]
        public struct InputUnion {
            [FieldOffset(0)] public KeyboardInput Keyboard;
            [FieldOffset(0)] public MouseInput Mouse;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct Input {
            public uint Type;
            public InputUnion Data;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern uint SendInput(uint count, [In] Input[] inputs, int size);

        public static Input[] Build(string text) {
            if (String.IsNullOrEmpty(text) || text.Length > MaximumCodeUnits) {
                throw new ArgumentException("unicode-input-length");
            }
            for (int i = 0; i < text.Length; i++) {
                if (Char.IsHighSurrogate(text[i])) {
                    if (i + 1 >= text.Length || !Char.IsLowSurrogate(text[i + 1])) {
                        throw new ArgumentException("unicode-input-surrogate");
                    }
                    i++;
                } else if (Char.IsLowSurrogate(text[i])) {
                    throw new ArgumentException("unicode-input-surrogate");
                }
            }
            Input[] inputs = new Input[text.Length * 2];
            for (int i = 0; i < text.Length; i++) {
                if (text[i] == '\r' || text[i] == '\n') {
                    // Rich text boxes take a line break from the Enter key only.
                    inputs[i * 2] = KeyEvent(0x0D, false, false);
                    inputs[i * 2 + 1] = KeyEvent(0x0D, true, false);
                    continue;
                }
                Input down = new Input();
                down.Type = 1; // INPUT_KEYBOARD
                down.Data.Keyboard.Scan = text[i];
                down.Data.Keyboard.Flags = 4; // KEYEVENTF_UNICODE
                inputs[i * 2] = down;
                Input up = down;
                up.Data.Keyboard.Flags = 6; // KEYEVENTF_UNICODE | KEYEVENTF_KEYUP
                inputs[i * 2 + 1] = up;
            }
            return inputs;
        }

        public static void RequireComplete(uint inserted, uint requested) {
            if (requested == 0 || inserted != requested) {
                // An unknown prefix may already be inserted. Never replay it.
                throw new InvalidOperationException("unicode-input-incomplete inserted="
                    + inserted + " requested=" + requested);
            }
        }

        [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
        [DllImport("user32.dll")] private static extern IntPtr GetKeyboardLayout(uint thread);
        [DllImport("imm32.dll")] private static extern IntPtr ImmGetDefaultIMEWnd(IntPtr window);
        [DllImport("user32.dll")]
        private static extern IntPtr SendMessageTimeout(IntPtr window, uint message, UIntPtr word, IntPtr data, uint flags, uint timeout, out UIntPtr result);

        private static bool JapaneseImeOn() {
            IntPtr window = GetForegroundWindow();
            uint process;
            if ((GetKeyboardLayout(GetWindowThreadProcessId(window, out process)).ToInt64() & 0xffff) != 0x411) { return false; }
            UIntPtr open;
            return SendMessageTimeout(ImmGetDefaultIMEWnd(window), 0x283, new UIntPtr(5u), IntPtr.Zero, 2, 500, out open) != IntPtr.Zero
                && open != UIntPtr.Zero; // WM_IME_CONTROL, IMC_GETOPENSTATUS
        }

        // Queued behind the keys before it, so the window has taken those once the IME follows.
        private static void SwitchIme(bool on) {
            ushort key = on ? (ushort)0x16 : (ushort)0x1A; // VK_IME_ON, VK_IME_OFF
            InsertEvents(new[] { KeyEvent(key, false, false), KeyEvent(key, true, false) });
            for (int i = 0; i < 100 && JapaneseImeOn() != on; i++) { System.Threading.Thread.Sleep(20); }
        }

        public static uint Insert(string text) {
            Input[] inputs = Build(text);
            // Windows' Japanese IME takes typed kana for its own input: it changes and reorders them. ASCII passes.
            bool ime = false;
            foreach (char c in text) { if (c > 0x7f) { ime = JapaneseImeOn(); break; } }
            if (!ime) { return InsertEvents(inputs); }
            SwitchIme(false);
            try { return InsertEvents(inputs); } finally { SwitchIme(true); }
        }
    }
}
