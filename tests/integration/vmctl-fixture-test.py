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

import vmctl_fixture

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import vmctl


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
        line = self.cli("windows").splitlines()[1]
        target, state, bounds, title = line.split("\t")
        self.assertEqual(target, f"{row['hwnd']}:{row['pid']}")
        self.assertEqual((state, bounds, title), ("foreground", "800x600 at -4,50", repr(row["title"])))
        self.assertIn("in front", self.cli("focus-window", target))
        self.assertFalse([c for c in self.fixture.commands if not c.startswith(("WINLIST ", "PING BVCONTROLS2 "))])
        self.fixture.window_flags = "min=1"
        self.assertIn("\tminimized\t", self.cli("windows"))
        self.fixture.window_flags = "pop=1 bar=1"
        self.assertIn("\ttaskbar\t", self.cli("windows"))

    def test_wait_title_does_not_fall_back_to_an_unrelated_foreground_window(self):
        self.fixture.window_flags = "min=1"
        self.fixture.other_windows = ["7 9 0 0 800 600 T3RoZXI= fg=1"]  # Other
        text = self.cli("windows", "--wait-title", "문서")
        self.assertIn("minimized", text.splitlines()[-1])
        self.assertEqual(len(self.fixture.commands), 1)
        self.assertEqual(json.loads(self.cli("windows", "--json"))["controlsWindow"], "7:9")
        self.fixture.window_flags = ""
        self.assertEqual(json.loads(self.cli("windows", "--wait-title", "문서", "--json"))["controlsWindow"], "123:456")

    def test_native_lifecycle(self):
        f = self.fixture
        records = json.loads(self.cli("list", "--json"))["records"]
        self.assertEqual(len(records), 2)
        self.assertEqual(f.calls, [["app", "--library", str(f.library), "list", "--json"]])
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

    def test_controls_are_listed_and_one_is_pressed_once(self):
        f = self.fixture
        data = json.loads(self.cli("windows", "123:456", "--json"))
        self.assertIs(data["complete"], True)
        self.assertEqual(data["controls"], [
            dict(type="button", name="칠 🙂", enabled=True, x=20, y=10, width=60, height=40, automationId="num7Button"),
            dict(type="edit", name="", enabled=True, x=20, y=60, width=200, height=24, password=True),
            dict(type="document", name="", enabled=False, x=20, y=90, width=200, height=24, value="칠 🙂")])
        self.assertIn("Pressed once", self.cli("press-control", "--no-state", "123:456", "button", "칠 🙂", "--id", "num7Button"))
        self.assertIn("No visible control", self.cli("press-control", "123:456", "button", "팔", success=False))
        self.assertEqual(len(f.commands), 4)
        self.assertRegex(f.commands[1], r"^PING BVCONTROLS2 [0-9a-f-]{36} list 123 456$")
        self.assertRegex(f.commands[2], r"^PING BVCONTROLS2 [0-9a-f-]{36} press 123 456 button [A-Za-z0-9+/]+=* bnVtN0J1dHRvbg==$")

    def test_a_field_is_set_once_and_the_result_includes_the_screen_state(self):
        data = json.loads(self.cli("set-field", "123:456", "edit", "이름", "--stdin", "--json", stdin="첫 줄\n둘"))
        self.assertIs(data["requested"], True)
        self.assertEqual([row["hwnd"] for row in data["windows"]], ["123"])
        self.assertEqual((len(data["controls"]), data["complete"]), (3, True))
        sent, listed, read = self.fixture.commands
        self.assertRegex(sent, r"^PING BVCONTROLS2 [0-9a-f-]{36} set 123 456 edit ")
        self.assertEqual(base64.b64decode(sent.split()[-1]).decode(), "첫 줄\n둘")
        self.assertIn("hasn't confirmed", self.cli("set-field", "--no-state", "123:456", "edit", "이름", "", success=False))
        self.assertEqual(len(self.fixture.commands), 4)

    def test_linux_uses_the_vms_own_devices_and_names_what_needs_guest_tools(self):
        f = self.fixture
        (f.library / f.vm / "linux").touch()
        self.cli("key", "down:w")
        self.cli("key", "up:w")
        self.cli("key", "ctrl+alt+t")
        self.cli("text", "ls -la\n" + "x" * 40)
        self.cli("pointer", "rightclick:120x80")
        ref = json.loads(self.cli("screenshot", f.library.parent / "linux.png"))["ref"]
        self.cli("pointer", "middleclick:1x0", "--on", ref)
        self.cli("pointer", "scroll:-3@120x80")
        self.assertEqual(f.live, ["KEY down:w", "KEY up:w", "KEY ctrl+alt+t", "KEY text-hex:" + b"ls -la".hex(), "KEY enter",
                                  "KEY text-hex:" + "78" * 32, "KEY text-hex:" + "78" * 8, "POINTER right-click:120x80",
                                  "POINTER middle-press:24576x16384", "POINTER release:24576x16384", "POINTER scroll:-3@120x80"])
        sent = len(f.live)
        self.assertIn("US keyboard", self.cli("text", "한", success=False))
        self.assertIn("key name", self.cli("key", "enter\nRESET", success=False))
        self.assertIn("size changed", self.cli("pointer", "click:0x0", "--on", ref.replace("2x1", "4x4"), success=False))
        self.assertIn("needs Guest Tools", self.cli("windows", success=False))
        self.assertEqual(len(f.live), sent)
        self.assertIn("rejected", self.cli("key", "nokey", success=False))
        self.assertEqual(f.commands, [])

    def test_linux_rejects_invalid_pointer_positions_before_writing_to_the_device(self):
        f = self.fixture
        (f.library / f.vm / "linux").touch()
        for value in ("move:32768x0", "move:0x-1", "move:1x2,3x4", "drag:1x2", "scroll:0@1x2", "scroll:128@1x2"):
            with self.subTest(value=value):
                self.assertIn("Nothing was sent", self.cli("pointer", value, success=False))
        ref = json.loads(self.cli("screenshot", f.library.parent / "linux.png"))["ref"]
        self.assertIn("Nothing was sent", self.cli("pointer", "scroll:-129@1x0", "--on", ref, success=False))
        self.assertEqual(f.live, [])
        self.cli("pointer", "move:32767x0")
        self.cli("pointer", "drag:0x0,32767x32767")
        self.cli("pointer", "scroll:-128@1x0", "--on", ref)
        self.assertEqual(f.live, ["POINTER move:32767x0", "POINTER drag:0x0:32767x32767", "POINTER scroll:-128@24576x16384"])

    def test_linux_pointer_waits_for_a_published_picture_after_the_display_resets(self):
        f = self.fixture
        (f.library / f.vm / "linux").touch()
        ref = json.loads(self.cli("screenshot", f.library.parent / "linux.png"))["ref"]
        display = f.library / f.vm / "logs/hvf/display.fb"
        frame = bytearray(display.read_bytes())
        frame[24:32] = bytes(8)  # Valid size, no picture yet.
        display.write_bytes(frame)
        self.assertIn("screenshot", self.cli("pointer", "click:1x0", "--on", ref, success=False))
        self.assertEqual(f.live, [])
        frame[24] = 4
        display.write_bytes(frame)
        self.cli("pointer", "click:1x0", "--on", ref)
        self.assertEqual(f.live, ["POINTER click:24576x16384"])

    def test_sleeping_linux_needs_a_wake_not_an_agent_install(self):
        f = self.fixture
        bundle = f.library / f.vm
        (bundle / "linux").touch()
        state = bundle / "state"
        asleep = dict(token="fixture-run", asleep=True)
        self.cli("key", "down:shift")
        state.write_text(json.dumps(asleep))
        source = f.library.parent / "notes.txt"
        source.write_text("sample")
        for args in [("wait-guest",), ("exec", "--file", source), ("get-file", vmctl_fixture.LINUX_FILE, source.with_suffix(".out")),
                     ("put-file", source), ("text", "hello"), ("pointer", "move:1x0"), ("key", "down:shift")]:
            with self.subTest(command=args[0]):
                self.assertIn("Linux is asleep", self.cli(*args, success=False))
        self.assertEqual(f.commands, [])
        self.assertEqual(f.live, ["KEY down:shift"])
        self.assertIn("release", self.cli("key", "up:shift"))
        state.write_text(json.dumps(dict(asleep, paused=True)))
        self.assertIn("paused", self.cli("key", "space", success=False))
        self.assertEqual(f.live, ["KEY down:shift", "KEY up:shift"])

    def test_linux_runs_a_shell_script_once_through_its_own_agent(self):
        f = self.fixture
        (f.library / f.vm / "linux").touch()
        script = f.library.parent / "script.sh"
        script.write_text("echo '한'\n")
        self.assertIn("last reported qemu-guest-agent ready", self.cli("wait-guest"))
        self.assertIn("synthetic guest output", self.cli("exec", "--file", script))
        verb, action, _, seconds, sent = f.commands[0].split()
        self.assertEqual((verb, action, base64.b64decode(sent).decode()), ("BVQGA", "exec", "echo '한'\n"))
        self.assertGreater(int(seconds), 0)
        script.write_text("refused")
        self.assertIn("not run: disabled", self.cli("exec", "--file", script, success=False))
        script.write_text("slow")
        self.assertIn("may still be running", self.cli("exec", "--file", script, success=False))
        self.assertEqual(len(f.commands), 3)
        (f.library / f.vm / "state").write_text(json.dumps({"token": "fixture-run", "agent": False}))
        self.assertIn("Nothing was sent", self.cli("exec", "--file", script, success=False))
        self.assertEqual(len(f.commands), 3)

    def test_linux_files_go_through_the_agent_and_keep_out_of_the_way(self):
        f = self.fixture
        root = f.library.parent
        (f.library / f.vm / "linux").touch()
        (root / "메모's.txt").write_text("from the Mac")
        data = json.loads(self.cli("put-file", root / "메모's.txt", "--json"))
        self.assertEqual(data["file"], dict(folder="/home/me/Desktop", name="메모 (2).txt", bytes=12))
        self.assertEqual(f.received, {"/var/tmp/bridgevm-put.abcdefghij/file": b"from the Mac"})
        self.assertEqual([line.split()[1] for line in f.commands], ["exec", "put", "exec"])
        self.cli("get-file", vmctl_fixture.LINUX_FILE, root / "result.txt")
        self.assertEqual((root / "result.txt").read_text(), "from Linux")
        if sys.platform == "darwin":
            mark = subprocess.run(["/usr/bin/xattr", "-p", "com.apple.quarantine", root / "result.txt"], capture_output=True, text=True)
            self.assertRegex(mark.stdout, "^0083;")
        self.assertIn("No such file", self.cli("get-file", "/nope", root / "nope", success=False))
        self.assertFalse((root / "nope").exists())
        (root / "full").touch()
        channel = f.library / f.vm / "metadata/hvf.ctl"
        before = channel.stat().st_size
        self.cli("put-file", root / "full", success=False)
        # Cleanup is fire-and-forget. Check the actual writes, not how far the fixture thread got.
        commands = channel.read_bytes()[before:].splitlines()
        self.assertEqual([line.split()[1] for line in commands], [b"exec", b"put", b"exec"])
        self.assertEqual(base64.b64decode(commands[-1].split()[-1]).decode(), "rm -rf /var/tmp/bridgevm-put.abcdefghij")

    def test_the_linux_script_saves_as_the_active_user_without_replacing_anything(self):
        root = self.fixture.library.parent / "linux"
        tools, home, shared, stage = (root / name for name in ("bin", "home me", "shared", "stage"))
        for folder in (tools, home / "Desktop", stage):
            folder.mkdir(parents=True)
        # Session 1 is the login screen, 2 an SSH login, 3 the desktop.
        for name, body in {
            "loginctl": '''[ "$1" = list-sessions ] && { printf "1 x\\n2 x\\n3 x\\n"; exit; }
case $2$4 in 1Class) v=greeter ;; 3Class|2Class) v=user ;; *Active) v=yes ;; 2Remote) v=yes ;; *Remote) v=no ;;
  3Name) v=me ;; *Name) v=other ;; *Type) v=wayland ;; esac; echo "$4=$v"''',
            "getent": f'[ "$2" = me ] && echo "me:x:1:1::{home}:/bin/sh"', "who": "",
            "runuser": f'echo "$2" >> "{root}/users"; shift 3; exec "$@"', "xdg-user-dir": 'echo "$HOME/Desktop"'}.items():
            (tools / name).write_text(f"#!/bin/sh\n{body}\n")
            (tools / name).chmod(0o755)
        (stage / "file").write_bytes(b"new\0")

        def publish(name):
            script = f"stage={vmctl.shlex.quote(str(stage))} name={vmctl.shlex.quote(name)}\n" + vmctl.LINUX_PUBLISH
            result = subprocess.run(["/bin/dash", "-c", script.replace("/var/tmp/bridgevm", str(shared))], text=True,
                                    capture_output=True, env={"PATH": f"{tools}:/usr/bin:/bin"}, timeout=10)
            self.assertEqual((result.returncode, result.stderr), (0, ""))
            path = Path(base64.b64decode(result.stdout).decode())
            self.assertEqual(path.read_bytes(), b"new\0")
            return path

        desktop = home / "Desktop"
        (desktop / "a $x's.txt").write_text("old")
        (desktop / "a $x's (2).txt").symlink_to("missing")
        self.assertEqual(publish("a $x's.txt"), desktop / "a $x's (3).txt")
        self.assertEqual((desktop / "a $x's.txt").read_text(), "old")
        self.assertEqual(publish("-n"), desktop / "-n")
        # An editor finishes saving the requested name while the guest is still
        # copying bytes. The copy must not appear early or replace that save.
        writer = tools / "cat"
        writer.write_text('''#!/bin/sh
if [ -e report.txt ]; then echo partial > ../exposed; fi
printf editor > .save && mv .save report.txt
exec /bin/cat "$@"
''')
        writer.chmod(0o755)
        copied = publish("report.txt")
        writer.unlink()
        self.assertFalse((home / "exposed").exists())
        self.assertEqual(copied, desktop / "report (2).txt")
        self.assertEqual((desktop / "report.txt").read_bytes(), b"editor")
        # Another save wins at the move itself. mv -n can return zero on a skip.
        move = tools / "mv"
        move.write_text('''#!/bin/sh
if [ "$1" = -n ] && [ ! -e late.txt ]; then printf late > late.txt; fi
exec /bin/mv "$@"
''')
        move.chmod(0o755)
        self.assertEqual(publish("late.txt"), desktop / "late (2).txt")
        move.unlink()
        self.assertEqual((desktop / "late.txt").read_bytes(), b"late")
        self.assertFalse(list(desktop.glob(".bridgevm-*")))
        long_name = "한" * 83 + "ab.txt"  # 255 UTF-8 bytes before numbering.
        (desktop / long_name).write_text("original")
        numbered = publish(long_name)
        self.assertEqual(numbered, desktop / ("한" * 82 + " (2).txt"))
        self.assertEqual((desktop / long_name).read_text(), "original")
        self.assertEqual(set((root / "users").read_text().split()), {"me"})
        (desktop / "a $x's (2).txt").unlink()
        for path in desktop.iterdir():
            path.unlink()
        desktop.rmdir()
        self.assertEqual(publish(".rc"), home / ".rc")
        (tools / "getent").write_text("#!/bin/sh\n")  # Nobody at the screen.
        self.assertEqual(publish("b.txt"), shared / "b.txt")
        self.assertEqual(publish("b.txt"), shared / "b (2).txt")

    def test_windows_scroll_checks_the_published_size_even_when_the_crop_still_fits(self):
        f = self.fixture
        display = f.library / f.vm / "logs/hvf/display.fb"
        image = f.library.parent / "tile.png"
        ref = json.loads(self.cli("screenshot", image, "--crop", "0,0,1,1"))["ref"]
        pixels = bytearray(display.read_bytes())
        for width, sequence in [(1, 4), (2, 0)]:
            pixels[8], pixels[24] = width, sequence
            display.write_bytes(pixels)
            error = self.cli("pointer", "scroll:-3@0x0", "--on", ref, success=False)
            self.assertIn("new screenshot", error)
        self.assertEqual(f.commands, [])
        pixels[24] = 6
        display.write_bytes(pixels)
        image.unlink()
        fresh = json.loads(self.cli("screenshot", image, "--crop", "1,0,1,1"))["ref"]
        self.cli("pointer", "scroll:-3@0x0", "--on", fresh)
        command, = f.commands
        self.assertEqual(base64.b64decode(command.split()[2]), b"scroll:-3@24576x16384")

    def test_scroll_rejects_confirmed_resize_before_the_new_frame_arrives(self):
        f = self.fixture
        logs = f.library / f.vm / "logs/hvf"
        image = f.library.parent / "old.png"
        ref = json.loads(self.cli("screenshot", image))["ref"]
        scroll = ("pointer", "scroll:1@0x0", "--on")
        block = ("BVAGENT CMD DISPLAYMODE 4 1 exit=0\n| BVDISPLAY target=4x1 before=2x1 after=4x1 result=0\r\n"
                 "| \nBVAGENT END DISPLAYMODE 4 1\n")
        with (logs / "run.log").open("a") as log:
            log.write("BVDISPLAY target=4x1 after=4x1 result=0\n")  # No host envelope.
            log.write(block.replace("DISPLAYMODE 4 1", "other").replace("| ", ""))
            log.write(block.replace("exit=0", "exit=1"))
            log.write(block.replace("result=0", "result=-2"))
            log.write(block.replace("4 1", "2 1").replace("4x1", "2x1"))
        self.cli(*scroll, ref)
        for index, reply in enumerate((block, block.replace("| ", ""))):
            ref = json.loads(self.cli("screenshot", image.with_name(f"before-{index}.png")))["ref"]
            with (logs / "run.log").open("a") as log:
                log.write(reply)
            self.assertIn("size changed", self.cli(*scroll, ref, success=False))
        self.assertEqual(len(f.commands), 1)
        display = logs / "display.fb"
        frame = bytearray(display.read_bytes())
        frame[8], frame[16], frame[24] = 4, 16, 4
        display.write_bytes(frame + bytes(8))
        fresh = json.loads(self.cli("screenshot", f.library.parent / "fresh.png"))["ref"]
        self.cli(*scroll, fresh)
        self.assertEqual(len(f.commands), 2)

    def test_failed_screenshot_write_leaves_the_name_free_for_retry(self):
        f = self.fixture
        display = f.library / f.vm / "logs/hvf/display.fb"
        image = f.library.parent / "frame.png"
        header = bytearray(display.read_bytes()[:64])
        header[8:20] = b"\x80\0\0\0\x80\0\0\0\0\x02\0\0"  # 128 x 128, stride 512
        display.write_bytes(header + os.urandom(128 * 512))
        # Limit only this subprocess. The PNG cannot fit, but the tiny app fixtures can.
        limit = ("import os,resource,signal,sys; signal.signal(signal.SIGXFSZ, signal.SIG_IGN); "
                 "resource.setrlimit(resource.RLIMIT_FSIZE, (4096, 4096)); "
                 "os.execv(sys.executable, [sys.executable, *sys.argv[1:]])")
        result = subprocess.run([sys.executable, "-c", limit, VMCTL, "--bridgevm", f.bridgevm,
                                 "--library", f.library, "screenshot", f.vm, image, "--json"],
                                text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 1, result)
        self.assertFalse(json.loads(result.stdout)["ok"])
        self.assertFalse(image.exists(), "an incomplete PNG blocks the next screenshot")
        self.assertFalse(list(image.parent.glob(".bridgevm-shot-*")))
        self.cli("screenshot", image)
        self.assertGreater(image.stat().st_size, 4096)

    def test_unpublished_frame_is_not_a_screenshot_or_a_change(self):
        display = self.fixture.library / self.fixture.vm / "logs/hvf/display.fb"
        output = self.fixture.library.parent / "frame.png"
        ref = json.loads(self.cli("screenshot", output))["ref"]
        output.unlink()
        pixels = bytearray(display.read_bytes())
        pixels[24], pixels[64] = 0, 99
        display.write_bytes(pixels)
        for args in [("--crop", "0,0,1,1"), ("--after-change", ref)]:
            self.assertIn("no complete picture yet", self.cli("screenshot", output, *args, success=False))
            self.assertFalse(output.exists())

    def test_changed_capture_is_bound_to_the_region_and_run(self):
        f = self.fixture
        logs = f.library / f.vm / "logs/hvf"
        display = logs / "display.fb"
        first, second = f.library.parent / "first.png", f.library.parent / "second.png"
        baseline = json.loads(self.cli("screenshot", first, "--crop", "1,0,1,1"))
        ref = baseline["ref"]
        self.assertNotIn("fixture-run", ref)
        self.assertNotIn("rgbDigest", baseline)
        pixels = bytearray(display.read_bytes())
        pixels[24] = 4
        pixels[-4] = 0
        display.write_bytes(pixels)
        changed = json.loads(self.cli("screenshot", second, "--after-change", ref))
        self.assertEqual((changed["cropX"], changed["width"], changed["sourceWidth"]), (1, 1, 2))
        self.assertNotEqual(first.read_bytes(), second.read_bytes())
        self.assertNotEqual(ref, changed["ref"])
        second.unlink()
        args = ["screenshot", second, "--after-change", ref]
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
                         ["KEYINPUT", "POINTERINPUT", "TEXTINPUT", "TEXTINPUT", "powershell.exe"])
        self.assertEqual(base64.b64decode(f.commands[3].split()[2]).decode(), "🙂")
        png = f.library.parent / "frame.png"
        frame = json.loads(self.cli("screenshot", png))
        self.assertEqual((frame["width"], frame["height"]), (2, 1))
        self.assertTrue(png.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"))


if __name__ == "__main__":
    unittest.main()
