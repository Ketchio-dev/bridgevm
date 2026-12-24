"""Offline WINLIST checks using only a synthetic control file and run log."""
import base64
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from vmctl_windows import WindowError, parse_buttons, window_target, windows


class Buttons(unittest.TestCase):
    def test_canonical_request_and_complete_bounded_rows_only(self):
        self.assertEqual(window_target(f"{2**63 - 1}:{2**32 - 1}"), (str(2**63 - 1), 2**32 - 1))
        for target in ("0:1", "01:2", "1:٢", "1:2\n", f"{2**63}:2", f"1:{2**32}"):
            with self.assertRaises(WindowError):
                window_target(target)
        request = f"BVCONTROLS1 {uuid.uuid4()} 7 9"
        bounds = (4, 8, 100, 50)
        header = request + " 4 8 100 50 "
        row = "\nBUTTON 4 8 100 50 - QQ=="
        self.assertEqual(parse_buttons(header + "0", request, bounds), [])
        self.assertEqual(len(parse_buttons(header + "128" + row * 128, request, bounds)), 128)
        large = base64.b64encode(b"a" * 512).decode()
        self.assertEqual(parse_buttons(header + "1" + row.replace("QQ==", large), request, bounds)[0]["automationId"], "a" * 512)
        for invalid in (header + "1", header + "0\n", header + "2" + row, header + "129" + row * 129,
                        header + "40" + row.replace("QQ==", large) * 40, header + "1" + row + " private",
                        header.replace(request, "BVCONTROLS1 other 7 9") + "0", header.replace("7 9 ", "7 8 ") + "0",
                        header.replace("100 50 ", "101 50 ") + "0", header + "1" + row.replace("4 8", "3 8"),
                        header + "1" + row.replace("100 50", "100 51"), header + "1" + row.replace("4 8", "04 8"),
                        header + "1" + row.replace("100 50", "0 50"), header + "1" + row.replace("QQ==", "QR=="),
                        header + "1" + row.replace("QQ==", "/w=="), header + "1" + row.replace("QQ==", ""),
                        header + "1" + row.replace("QQ==", base64.b64encode(b"a" * 513).decode())):
            with self.assertRaises(WindowError) as error:
                parse_buttons(invalid, request, bounds)
            self.assertNotIn("private", str(error.exception))


class WindowInventory(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        bundle = Path(temp.name)
        self.ctl = bundle / "metadata/hvf.ctl"
        self.ctl.parent.mkdir()
        self.log = bundle / "run.log"
        self.guest = SimpleNamespace(bundle=bundle, evidence=bundle, identity=("app", "run", os.getpid()),
                                     options=SimpleNamespace(timeout=1), check=Mock())

    def request(self, *chunks):
        request = uuid.uuid4()
        command = b"WINLIST " + str(request).encode()
        prefix = b"BVAGENT " + command + b" "
        self.log.write_bytes(prefix + b"WINEND\n")  # Even a matching old line must not satisfy this call.
        self.ctl.write_bytes(b"prior\n")
        replies = iter(chunks)
        now = 0

        def tick(delay):
            nonlocal now
            now += delay
            self.assertEqual(self.ctl.read_bytes(), b"prior\n" + command + b"\n")
            chunk = next(replies, b"")
            with self.log.open("ab") as log:
                log.write(chunk.replace(b"@ ", prefix).replace(b"#", command))

        with patch("vmctl_windows.uuid.uuid4", return_value=request), patch("vmctl_windows.time") as clock:
            clock.monotonic.side_effect = lambda: now
            clock.sleep.side_effect = tick
            return windows(self.guest)

    def test_only_new_matching_complete_rows_in_guest_order(self):
        title = "\ufeff 한글 — 📝\nWINEND "
        rows = self.request(b"BVAGENT WINLIST WINEND\n| @ WINEND\nBVAGENT WINCHANGED\n"
                            b"@ WIN 18446744073709551615 7 -32000 -32000 640 480 " + base64.b64encode(title.encode()),
                            b" min=1 later=x\r\nBVAGENT WINLIST 11111111-1111-1111-1111-111111111111 WINEND\n"
                            b"@ WIN 42 9 -1 0 1 32768 QQ==\n@ WIN", b"END\r\n")
        self.assertEqual(rows, [dict(hwnd="18446744073709551615", pid=7, x=-32000, y=-32000,
                                     width=640, height=480, title=title, minimized=True, foreground=False,
                                     popup=False, taskbar=False, owner=None),
                                dict(hwnd="42", pid=9, x=-1, y=0, width=1, height=32768, title="A",
                                     minimized=False, foreground=False, popup=False, taskbar=False, owner=None)])
        self.assertEqual(self.guest.check.call_args_list, [call(), call(after_reply=True)])

    def test_optional_window_flags_and_owner_ignore_unrelated_metadata(self):
        popup, taskbar = self.request(
            b"@ WIN 7 3 10 20 30 40 QQ== fg=1 later=x exe=YXBwLmV4ZQ== own=00042 pop=1\n"
            b"@ WIN 9 4 0 760 1280 40 Qg== pop=1 bar=1 own=18446744073709551616\n@ WINEND\n")
        self.assertEqual(popup, dict(hwnd="7", pid=3, x=10, y=20, width=30, height=40, title="A",
                                     foreground=True, minimized=False, popup=True, taskbar=False, owner="42"))
        self.assertEqual(taskbar, dict(hwnd="9", pid=4, x=0, y=760, width=1280, height=40, title="B",
                                       foreground=False, minimized=False, popup=True, taskbar=True, owner=None))

    def test_empty_is_not_missing_or_partial(self):
        self.assertEqual(self.request(b"@ WINEND\n"), [])
        with self.assertRaisesRegex(WindowError, "Timed out"):
            self.request(b"@ WIN 4 1 0 0 10 10 QQ==\n@ WINEND")

    def test_bad_or_failed_reply_never_returns_a_partial_list(self):
        for bad in (b"@ malformed=WIN bad", b"@ WIN 004 1 0 0 1 1 QQ==", b"@ WIN 0 1 0 0 1 1 QQ==",
                    b"@ WIN 18446744073709551616 1 0 0 1 1 QQ==", b"@ WIN 5 4294967296 0 0 1 1 QQ==",
                    b"@ WIN 5 1 -32769 0 1 1 QQ==", b"@ WIN 5 1 0 0 0 1 QQ==", b"@ WIN 5 1 0 0 1 1 !!!",
                    b"@ WIN 5 1 0 0 1 1 /w==", b"@ -> ERR WINLIST unavailable", b"BVAGENT CMD # exit=255",
                    b"BVAGENT re-READY guest", b"PSCI SYSTEM_RESET: reboot 1/8"):
            with self.subTest(bad=bad), self.assertRaises(WindowError):
                self.request(b"@ WIN 4 1 0 0 1 1 QQ==\n" + bad + b"\n@ WINEND\n")

    def test_replaced_log_is_not_a_receipt(self):
        def replace(*, after_reply=False):
            if after_reply:
                self.log.rename(self.log.with_suffix(".old"))
                self.log.touch()

        self.guest.check.side_effect = replace
        with self.assertRaisesRegex(WindowError, "Run log changed"):
            self.request(b"@ WINEND\n")

    def test_run_change_at_receipt_discards_the_result(self):
        self.guest.check.side_effect = [None, RuntimeError("run changed")]
        with self.assertRaisesRegex(RuntimeError, "run changed"):
            self.request(b"@ WINEND\n")


if __name__ == "__main__":
    unittest.main()
