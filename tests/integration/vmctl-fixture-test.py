"""Run the real vmctl subprocess against a temporary native CLI and guest, never a VM."""
import base64
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import vmctl_fixture


VMCTL = Path(__file__).resolve().parents[2] / "scripts/vmctl.py"


class FixtureTest(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        temp = stack.enter_context(tempfile.TemporaryDirectory())
        self.fixture = stack.enter_context(vmctl_fixture.library(Path(temp)))

    def cli(self, command, *args, stdin=None, success=True):
        f = self.fixture
        vm = [] if command == "list" else [f.vm]
        result = subprocess.run([sys.executable, VMCTL, "--bridgevm", f.bridgevm, "--library", f.library,
                                 "--timeout", "3", command, *vm, *args], input=stdin, text=True,
                                capture_output=True, timeout=10)
        self.assertEqual(result.returncode == 0, success, result)
        return result.stdout if success else result.stderr

    def test_plain_windows_gives_the_focus_target_and_state_without_guessing(self):
        row, = json.loads(self.cli("windows", "--json"))["windows"]
        _, line = self.cli("windows").splitlines()
        target, state, bounds, title = line.split("\t")
        self.assertEqual(target, f"{row['hwnd']}:{row['pid']}")
        self.assertEqual((state, bounds, title), ("foreground", "800x600 at -4,50", repr(row["title"])))
        self.assertIn("foreground", self.cli("focus-window", target))
        self.assertTrue(all(c.startswith("WINLIST ") for c in self.fixture.commands))
        self.fixture.window_flags = "min=1"
        self.assertIn("\tminimized\t", self.cli("windows"))
        self.fixture.window_flags = "pop=1 bar=1"
        self.assertIn("\ttaskbar\t", self.cli("windows"))

    def test_only_the_fixture_library_is_accepted(self):
        f = self.fixture
        for args in ([], ["--library", "library"], ["--library", str(f.library.parent)]):
            result = subprocess.run([f.bridgevm, "app", "list", *args, "--json"],
                                    text=True, capture_output=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")

    def test_native_lifecycle(self):
        f = self.fixture
        records = json.loads(self.cli("list", "--json"))["records"]
        self.assertEqual(len(records), 2)
        self.assertEqual(f.calls, [["app", "list", "--json", "--library", str(f.library)]])
        self.assertEqual(json.loads(self.cli("inspect", "--json"))["records"], [records[0]])
        self.assertTrue(json.loads(self.cli("readiness", "--json"))["launchReady"])
        process = json.loads(self.cli("status", "--json"))["sessions"][0]["ownedProcess"]
        self.assertEqual(process["processID"], os.getpid())
        self.assertTrue(json.loads(self.cli("pause", "--json"))["requested"])
        self.assertIn("paused", self.cli("key", "enter", success=False))
        self.assertTrue(json.loads(self.cli("resume", "--json"))["requested"])
        self.cli("wait-guest")
        self.assertTrue(json.loads(self.cli("stop", "--json"))["complete"])
        self.cli("wait-guest", success=False)
        self.assertTrue(json.loads(self.cli("start", "--json"))["started"])
        self.cli("wait-guest")
        current = json.loads(self.cli("status", "--json"))["sessions"][0]["ownedProcess"]
        self.assertNotEqual(current["token"], process["token"])
        self.assertEqual(f.commands, [])

    def test_controls_correlates_one_read_between_two_foreground_lists(self):
        f = self.fixture
        f.window = "123 456 20 10 800 600"
        data = json.loads(self.cli("controls", "123:456", "--json"))
        self.assertEqual(data["window"], dict(hwnd="123", pid=456, x=20, y=10, width=800, height=600))
        self.assertEqual(data["buttons"], [dict(name="칠 🙂", automationId="num7Button", x=20, y=10, width=60, height=40),
                                           dict(name="", automationId="", x=760, y=570, width=60, height=40)])
        self.assertNotIn("title", json.dumps(data))
        self.assertEqual([c.split()[0] for c in f.commands], ["WINLIST", "PING", "WINLIST"])
        self.assertRegex(f.commands[1], r"^PING BVCONTROLS1 [0-9a-f-]{36} 123 456$")

    def test_controls_discards_results_after_a_move_or_run_change(self):
        f = self.fixture
        original = vmctl_fixture.reply
        for change in ("move", "run"):
            f.window = "123 456 20 10 800 600"
            def reply(command):
                if change == "move":
                    f.window = "123 456 21 10 800 600"
                else:
                    (f.library / f.vm / "state").write_text(json.dumps(dict(token="new-run")))
                return original(command)
            with patch.object(vmctl_fixture, "reply", reply):
                error = self.cli("controls", "123:456", success=False)
            self.assertIn("moved" if change == "move" else "run changed", error)
            self.assertNotIn("num7Button", error)
        self.assertEqual(sum(c.startswith("PING ") for c in f.commands), 2)

    def test_changed_capture_is_bound_to_the_file_region_and_run(self):
        f = self.fixture
        logs = f.library / f.vm / "logs/hvf"
        display = logs / "display.fb"
        first, second = f.library.parent / "first.png", f.library.parent / "second.png"
        baseline = json.loads(self.cli("screenshot", first, "--with-change-ref", "--crop", "1,0,1,1"))
        ref = baseline["changeRef"]
        self.assertNotIn("fixture-run", ref)
        self.assertNotIn("rgbDigest", baseline)
        pixels = bytearray(display.read_bytes())
        pixels[24] = 4
        pixels[-4] = 0
        display.write_bytes(pixels)
        changed = json.loads(self.cli("screenshot", second, "--after-change", ref))
        self.assertEqual((changed["cropX"], changed["width"], changed["sourceWidth"]), (1, 1, 2))
        self.assertNotEqual(first.read_bytes(), second.read_bytes())
        self.assertNotEqual(ref, changed["changeRef"])
        second.unlink()
        display.rename(logs / "old.fb")
        display.write_bytes(pixels)
        args = ["screenshot", second, "--after-change", ref]
        self.assertIn("framebuffer", self.cli(*args, success=False).lower())
        self.assertFalse(second.exists())
        (logs / "old.fb").replace(display)
        with (logs / "run.log").open("a") as log:
            print("BVAGENT re-READY guest", file=log)
        self.assertIn("restart", self.cli(*args, success=False))
        self.assertFalse(second.exists())
        self.assertEqual(f.commands, [])

    def test_guest_round_trip(self):
        f = self.fixture
        self.cli("key", "ctrl+v")
        self.cli("pointer", "click:120x80")
        self.assertIn("accepted_codepoints=1", self.cli("text", "🙂"))
        self.assertEqual(self.cli("exec", stdin="throw 'never executed'").strip(), vmctl_fixture.EXEC_OUTPUT)
        self.assertEqual([line.split()[0] for line in f.commands],
                         ["KEYINPUT", "POINTERINPUT", "INPUTCAPS", "TEXTINPUT", "powershell.exe"])
        self.assertEqual(base64.b64decode(f.commands[3].split()[2]).decode(), "🙂")
        png = f.library.parent / "frame.png"
        frame = json.loads(self.cli("screenshot", png))
        self.assertEqual((frame["width"], frame["height"]), (2, 1))
        self.assertTrue(png.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"))


if __name__ == "__main__":
    unittest.main()
