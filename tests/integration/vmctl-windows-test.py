"""Guest window and button replies, without an app or a VM."""
import base64
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from vmctl_windows import ControlError, windows


class Guest:
    def __init__(self, *replies):
        self.replies = list(replies)

    def send(self, command):
        self.command = command.encode()

    def next_line(self):
        return self.replies.pop(0).replace(b"@", b"BVAGENT " + self.command)


class WindowInventory(unittest.TestCase):
    def test_complete_list_in_guest_order_with_optional_tokens(self):
        title = "\ufeff 한글 — 📝\nWINEND "
        rows = windows(Guest(b"BVAGENT WINLIST other WINEND", b"BVAGENT WINCHANGED",
                             b"@ WIN 18446744073709551615 7 -32000 -32000 640 480 " + base64.b64encode(title.encode()) + b" min=1 later=x\r",
                             b"@ WIN 7 3 10 20 30 40 QQ== fg=1 exe=YXBwLmV4ZQ== own=42 pop=1",
                             b"@ malformed=WIN bad", b"@ WIN 9 4 0 760 1280 40 Qg== pop=1 bar=1", b"@ WINEND\r"))
        flags = dict(foreground=False, minimized=False, popup=False, taskbar=False, owner=None)
        self.assertEqual(rows, [
            dict(flags, hwnd="18446744073709551615", pid=7, x=-32000, y=-32000, width=640, height=480, title=title, minimized=True),
            dict(flags, hwnd="7", pid=3, x=10, y=20, width=30, height=40, title="A", foreground=True, popup=True, owner="42"),
            dict(flags, hwnd="9", pid=4, x=0, y=760, width=1280, height=40, title="B", popup=True, taskbar=True)])

    def test_a_failed_reply_never_returns_a_partial_list(self):
        for bad in (b"@ -> ERR WINLIST unavailable", b"BVAGENT CMD WINLIST exit=255"):
            guest = Guest(b"@ WIN 4 1 0 0 1 1 QQ==", bad.replace(b"CMD WINLIST", b"CMD #"))
            read = guest.next_line
            guest.next_line = lambda: read().replace(b"#", guest.command)
            with self.assertRaises(ControlError):
                windows(guest)


if __name__ == "__main__":
    unittest.main()
