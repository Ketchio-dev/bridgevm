"""python3 scripts/linux/test-run-desktop.py — real APFS clones, no VM or guest media."""

import base64
from contextlib import ExitStack
import fcntl
import json
import os
from pathlib import Path
import select
import shlex
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch
import zlib


LAUNCHER = Path(__file__).with_name("run-desktop.py")
PROBE = r'''#!/bin/bash
set -eu
[[ $BRIDGEVM_BOOT_PROBE_STOP_ON_LINUX == 0 && $BRIDGEVM_BOOT_PROBE_WATCHDOG_DISABLED == 1 ]] || exit 91
[[ $BRIDGEVM_DISABLE_XHCI == 0 && ${BRIDGEVM_RAMFB:-0} == 0 && $BRIDGEVM_VIRTIO_GPU == 1 ]] || exit 91
[[ -s $BRIDGEVM_AARCH64_UEFI_CODE ]] || exit 91
[[ $BRIDGEVM_LINUX_KEYBOARD == 1 ]] || exit 91
[[ -z ${BRIDGEVM_NVME_DISK2:-}${BRIDGEVM_VIRTIO_CONSOLE:-}${BRIDGEVM_VIRTIO_GPU_3D_BIND_ID:-} ]] || exit 91
[[ $BRIDGEVM_NVME_DISK_WRITABLE == 1 && $BRIDGEVM_AARCH64_UEFI_VARS_WRITABLE == 1 ]] || exit 91
[[ $(<"$BRIDGEVM_NVME_DISK") == disk && $(<"$BRIDGEVM_AARCH64_UEFI_VARS") == vars ]] || exit 91
echo changed > "$BRIDGEVM_NVME_DISK"
echo changed > "$BRIDGEVM_AARCH64_UEFI_VARS"
run=${BRIDGEVM_DISPLAY_EXPORT_FB%/display.fb}
[[ $BRIDGEVM_INPUT_CONTROL == "$run/input.ctl" && -f $run/input.ctl ]] || exit 91
echo frame > "$run/display.fb"
echo cursor > "$run/display.cursor"
echo serial > "$BRIDGEVM_BOOT_PROBE_SERIAL_OUT"
if [[ -n ${BRIDGEVM_VIRTIO_GPU_3D:-} ]]; then
    [[ $BRIDGEVM_VIRTIO_GPU_3D == 1 && $BRIDGEVM_LINUX_VENUS == 1 ]] || exit 91
    [[ $BRIDGEVM_VIRTIO_GPU_3D_PROTOCOL == venus && $BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB == 512 ]] || exit 91
    echo "$RENDER_SERVER_EXEC_PATH $VK_ICD_FILENAMES"
fi
'''
REPORT = '''echo 'fixture
=== EDK2 boot probe (with Apple hv_gic) ===
stop: PSCI 0x84000008 (system off)
serial raw bytes: 0 output bytes: 0
--- serial (tail) ---

--- end ---'
'''


@unittest.skipUnless(sys.platform == "darwin", "requires macOS clonefile")
class Desktop(unittest.TestCase):
    def setUp(self):
        # A long Darwin TMPDIR can exceed sockaddr_un.sun_path with two random components.
        scratch = tempfile.TemporaryDirectory(prefix="lnx ")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        for name in ("disk", "vars"):
            path = self.root / name
            path.write_text(name)
            path.chmod(0o400)

    def launch(self, ending, *args, status=0):
        probe = self.root / "probe"
        probe.write_text(PROBE + ending)
        probe.chmod(0o700)
        result = subprocess.run(
            [sys.executable, "-B", LAUNCHER.resolve(), "disk", "probe", ".", "--vars", "vars", *args],
            cwd=self.root, capture_output=True, text=True, timeout=10,
            env=dict(os.environ, BRIDGEVM_RAMFB="1", BRIDGEVM_NVME_DISK2="extra", BRIDGEVM_VIRTIO_CONSOLE="1",
                     BRIDGEVM_VIRTIO_GPU_3D_BIND_ID="1", BRIDGEVM_VIRTIO_GPU_3D="1",
                     BRIDGEVM_VIRTIO_NET="1", BRIDGEVM_VIRTIO_NET_BACKEND="loopback"),
        )
        self.assertTrue(result.stdout.startswith("Logs: "), result)
        run = Path(result.stdout.splitlines()[0][6:])
        viewer = shlex.split(result.stdout.splitlines()[1].split(": ", 1)[1])
        executable = str(self.root / args[args.index("--viewer") + 1]) if "--viewer" in args else "viewer"
        self.assertEqual(viewer, [executable, str(run / "display.fb"), str(run / "input.ctl")])
        log = (run / "run.log").read_text()
        self.assertEqual(result.returncode, status, (result, log))
        self.assertEqual({p.name for p in run.iterdir()}, {"run.log", "serial.log"})
        self.assertEqual((run / "serial.log").read_text(), "serial\n")
        for name in ("disk", "vars"):
            self.assertEqual((self.root / name).read_text(), name)
            self.assertEqual((self.root / name).stat().st_mode & 0o777, 0o400)
        return log

    def stdio(self, ending, *args):
        probe = self.root / "probe"
        probe.write_text(PROBE + ending)
        probe.chmod(0o700)
        child = subprocess.Popen(
            [sys.executable, "-B", LAUNCHER.resolve(), "disk", "probe", ".", "--vars", "vars", "--stdio", *args],
            cwd=self.root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)

        def cleanup():
            if child.poll() is None:
                child.terminate()
            child.communicate(timeout=10)
        self.addCleanup(cleanup)
        return child

    def reply(self, child, line):
        child.stdin.write(line + b"\n")
        self.assertTrue(select.select([child.stdout], [], [], 5)[0], "No JSON reply")
        return json.loads(child.stdout.readline())

    def test_stdio_only_controls_its_child(self):
        child = self.stdio('''
while [[ ! -s $BRIDGEVM_INPUT_CONTROL && $SECONDS -lt 8 ]]; do sleep 0.05; done
sleep 0.25
cmp "$BRIDGEVM_INPUT_CONTROL" <(printf 'POWERBUTTON\\n')
''' + REPORT)
        self.assertTrue(self.reply(child, b'{"command":"status"}')["running"])
        for bad in [b'{"command":"key","key":"enter"}', b'{"command":"key","key":"enter","allowInput":true}',
                    b'not-json', b'\xff', b'[]', b'{"command":"RESET"}', b'{"command":"screenshot","path":"/tmp"}',
                    b'{"command":"request-power-button","pid":1}', b'{"command":"status","command":"request-power-button"}',
                    b'{"command":"screenshot","crop":[0,0,true,1]}', b' ' * 5000 + b'{"command":"request-power-button"}']:
            self.assertFalse(self.reply(child, bad)["ok"], bad[:80])
        button = b'{"command":"request-power-button"}'
        self.assertTrue(self.reply(child, button)["requested"])
        self.assertFalse(self.reply(child, button)["ok"])
        # EOF detaches, not a stop signal. The terminal event follows the report check.
        output, errors = child.communicate(timeout=10)
        self.assertEqual(child.returncode, 0, errors)
        self.assertEqual(json.loads(output), {"event": "exit", "probeExitCode": 0, "cleanPowerOff": True})
        self.assertIn(f"Launcher PID: {child.pid}".encode(), errors)
        self.assertIn(b"Logs: ", errors)
        self.assertIn(b"detached", errors)
        run, = self.root.glob("linux.*")
        self.assertEqual({p.name for p in run.iterdir()}, {"run.log", "serial.log"})
        self.assertEqual((self.root / "disk").read_text(), "disk")
        self.assertEqual((self.root / "vars").read_text(), "vars")

    def with_frame(self, width=2, height=1, pixels=b"\x01\x02\x03\0\x04\x05\x06\0", *, args=()):
        header = struct.pack("<6IQ32x", 0x42564642, 1, width, height, width * 4, 0x34325258, 2)
        (self.root / "frame").write_bytes(header + pixels)
        child = self.stdio('''
cat frame > "$run/display.fb"
touch ready
while [[ ! -e done && $SECONDS -lt 8 ]]; do sleep 0.05; done
[[ -e done ]]
''' + REPORT, *args)
        deadline = time.monotonic() + 5
        while not (self.root / "ready").exists():
            if child.poll() is not None or time.monotonic() > deadline:
                self.fail("Synthetic display not published")
            time.sleep(0.01)
        return child

    def test_allow_input_requires_explicit_stdio_before_clone(self):
        for flags in [("--allow-input",), ("--viewer", "viewer", "--allow-input"), ("--stdio", "--allow-in")]:
            result = subprocess.run([sys.executable, "-B", LAUNCHER.resolve(), "missing", "probe", ".", *flags],
                                    cwd=self.root, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 2, result)
            self.assertIn(b"--allow-in", result.stderr)
            self.assertFalse(list(self.root.glob("linux.*")))

    def test_frame_size_is_socket_only_and_reads_only_a_published_header(self):
        with ExitStack() as files, patch.object(sys, "path", [str(LAUNCHER.resolve().parents[1]), *sys.path]):
            from desktop_socket import SocketConsole
            from vmctl_frame import dimensions
            display, control = self.root / "display.fb", self.root / "input.ctl"
            console = SocketConsole(files, display, control)
            child = Mock()
            child.poll.return_value = None
            request = {"command": "frame-size"}
            header = struct.pack("<6IQ32x", 0x42564642, 1, 2, 1, 8, 0x34325258, 2)
            display.write_bytes(header + bytes(8))
            self.assertEqual(console.reply(child, b'{"command":"frame-size"}')["error"], "invalid-request")
            self.assertEqual(console.exchange(child, dict(request, crop=[0, 0, 1, 1]))["error"], "invalid-request")
            read = console.display.read

            def header_only(size=-1):
                self.assertGreaterEqual(size, 0)
                self.assertLessEqual(console.display.tell() + size, 64)
                return read(size)

            with patch.object(console.display, "read", side_effect=header_only) as reads:
                self.assertEqual(console.exchange(child, request), dict(ok=True, metadata=dict(
                    scope="last-published-2d-frame", width=2, height=1)))
                self.assertTrue(reads.called)
            for data in (header + bytes(7), header[:24] + bytes(48)):
                display.write_bytes(data)  # Truncated backing or sequence zero.
                self.assertEqual(console.exchange(child, request), dict(ok=False, error="frame-unavailable"))
            display.write_bytes(header + bytes(8))
            child.poll.side_effect = [None, 23]
            self.assertEqual(console.exchange(child, request), dict(ok=False, error="exited"))
            child.poll.side_effect = None

            def rotate(*args, **kwargs):
                size = dimensions(*args, **kwargs)
                display.rename(self.root / "old")
                display.write_bytes(header + bytes(8))
                return size

            with patch("desktop_socket.dimensions", side_effect=rotate):
                self.assertEqual(console.exchange(child, request), dict(ok=False, error="frame-unavailable"))
            with patch("desktop_socket.dimensions", side_effect=AssertionError("read after rotation")):
                self.assertEqual(console.exchange(child, request), dict(ok=False, error="frame-unavailable"))
            self.assertEqual(control.read_bytes(), b"")

    def test_resize_is_socket_only_and_shares_the_click_target(self):
        result = subprocess.run([sys.executable, "-B", LAUNCHER.resolve(), "missing", "probe", ".", "--stdio", "--allow-resize"],
                                cwd=self.root, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"--allow-resize requires --control-socket", result.stderr)
        with ExitStack() as files, patch.object(sys, "path", [str(LAUNCHER.resolve().parents[1]), *sys.path]):
            from desktop_socket import SocketConsole
            display, control = self.root / "display.fb", self.root / "input.ctl"
            console = SocketConsole(files, display, control, allow_click=True)
            child = Mock()
            child.poll.return_value = None
            display.write_bytes(struct.pack("<6IQ32x", 0x42564642, 1, 2, 1, 8, 0x34325258, 2) + bytes(8))

            def shot():
                return console.exchange(child, dict(command="screenshot"))["frameId"]

            def send(command, **args):
                return console.exchange(child, dict(command=command, sessionId=console.session, **args))

            def resize(frame, mode="1440x900"):
                return send("resize", frameId=frame, mode=mode)

            self.assertFalse(resize(shot())["ok"])  # Click alone never grants resize.
            console.allow_resize = True
            console.allow_click = False
            self.assertFalse(send("click", frameId=shot(), x=0, y=0)["ok"])
            self.assertFalse(send("key", key="left")["ok"])
            for bad in ("1280x800@100", "1280x800\nPOWERBUTTON", "1280X800", "800x600", None, ["1440x900"]):
                self.assertFalse(resize(shot(), bad)["ok"])
            old = shot()
            current = shot()
            self.assertEqual(resize(old)["error"], "stale-frame")
            with display.open("r+b") as fb:
                fb.seek(8)
                fb.write(struct.pack("<I", 1))
            self.assertEqual(resize(current)["error"], "stale-frame")
            frame = shot()
            original = display.rename(self.root / "original")
            display.write_bytes(original.read_bytes())
            self.assertEqual(resize(frame)["error"], "frame-unavailable")
            original.replace(display)
            frame = shot()
            from vmctl_frame import dimensions

            def rotate_after_read(*args, **kwargs):
                size = dimensions(*args, **kwargs)
                display.rename(original)
                display.write_bytes(original.read_bytes())
                return size

            with patch("desktop_socket.dimensions", side_effect=rotate_after_read):
                self.assertEqual(resize(frame)["error"], "frame-unavailable")
            original.replace(display)
            self.assertEqual(control.read_bytes(), b"")
            console.allow_click = True
            frame = shot()
            self.assertTrue(resize(frame)["queued"])
            self.assertFalse(send("click", frameId=frame, x=0, y=0)["ok"])
            frame = shot()
            self.assertTrue(send("click", frameId=frame, x=0, y=0)["queued"])
            self.assertFalse(resize(frame)["ok"])
            console.allow_input = True
            for command, fields in (("key", {"key": "left"}), ("request-power-button", {})):
                frame = shot()
                self.assertTrue(send(command, **fields)["ok"])
                self.assertFalse(resize(frame)["ok"])
            self.assertEqual(control.read_bytes(), b"RESIZE 1440x900\nPOINTER click:16384x16384\nKEY left\nPOWERBUTTON\n")

    def test_scroll_is_socket_only_and_cannot_click_or_reuse_a_target(self):
        result = subprocess.run([sys.executable, "-B", LAUNCHER.resolve(), "missing", "probe", ".", "--stdio", "--allow-scroll"],
                                cwd=self.root, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"--allow-scroll requires --control-socket", result.stderr)
        with ExitStack() as files, patch.object(sys, "path", [str(LAUNCHER.resolve().parents[1]), *sys.path]):
            from desktop_socket import SocketConsole
            display, control = self.root / "display.fb", self.root / "input.ctl"
            console = SocketConsole(files, display, control, allow_scroll=True)
            child = Mock()
            child.poll.return_value = None
            display.write_bytes(struct.pack("<6IQ32x", 0x42564642, 1, 2, 1, 8, 0x34325258, 2) + bytes(8))

            def shot():
                return console.exchange(child, dict(command="screenshot"))["frameId"]

            def send(command, **args):
                return console.exchange(child, dict(command=command, sessionId=console.session, **args))

            def scroll(frame, **changes):
                return send("scroll", frameId=frame, **{"x": 0, "y": 0, "direction": "up", **changes})

            self.assertFalse(send("click", frameId=shot(), x=0, y=0)["ok"])
            self.assertFalse(send("key", key="up")["ok"])
            self.assertFalse(send("resize", frameId=shot(), mode="1440x900")["ok"])
            for bad in (dict(direction=1), dict(direction="up\nKEY enter"), dict(direction="left"), dict(direction=[]),
                        dict(ticks=2), dict(y=True), dict(x=2)):
                self.assertFalse(scroll(shot(), **bad)["ok"])
            frame = shot()
            with display.open("r+b") as fb:
                fb.seek(8)
                fb.write(struct.pack("<I", 1))  # Source changed despite unchanged sequence.
            self.assertEqual(scroll(frame)["error"], "stale-frame")
            with display.open("r+b") as fb:
                fb.seek(8)
                fb.write(struct.pack("<I", 2))
            console.allow_click = console.allow_resize = True
            console.allow_scroll = False
            self.assertFalse(scroll(shot())["ok"])
            self.assertEqual(control.read_bytes(), b"")
            console.allow_scroll = True
            frame = shot()
            with patch("desktop_socket.capture", side_effect=AssertionError("unchanged frame reread")):
                self.assertTrue(scroll(frame)["queued"])
            self.assertFalse(send("click", frameId=frame, x=0, y=0)["ok"])
            frame = shot()
            self.assertTrue(send("resize", frameId=frame, mode="1280x800")["queued"])
            self.assertFalse(scroll(frame)["ok"])
            frame = shot()
            control.rename(self.root / "old")
            control.touch()
            self.assertEqual(scroll(frame)["error"], "control-unavailable")
            self.assertEqual(scroll(frame)["error"], "stale-frame")
            self.assertEqual(control.read_bytes(), b"")
            self.assertEqual((self.root / "old").read_bytes(), b"POINTER scroll:1@8192x16384\nRESIZE 1280x800\n")

    def test_drag_is_one_line_and_an_interrupted_one_blocks_later_input(self):
        with ExitStack() as files, patch.object(sys, "path", [str(LAUNCHER.resolve().parents[1]), *sys.path]):
            from desktop_socket import SocketConsole
            display, control = self.root / "display.fb", self.root / "input.ctl"
            console = SocketConsole(files, display, control, allow_click=True)
            child = Mock()
            child.poll.return_value = None
            display.write_bytes(struct.pack("<6IQ32x", 0x42564642, 1, 2, 1, 8, 0x34325258, 2) + bytes(8))

            def send(command, can_reply=None, **changes):
                frame = console.exchange(child, dict(command="screenshot"))["frameId"]
                args = dict(command=command, sessionId=console.session, frameId=frame, x=0, y=0)
                return console.exchange(child, dict(args, **changes), can_reply=can_reply)

            drag = dict(toX=1, toY=0)
            for command, bad in (("drag", {}), ("drag", dict(toX=1)), ("drag", dict(drag, toX=2)),
                                 ("drag", dict(drag, toY=False)), ("drag", dict(drag, hold=True)),
                                 ("double-click", drag), ("double-click", dict(x=2)), ("click", drag)):
                self.assertEqual(send(command, **bad)["error"], "invalid-request", (command, bad))
            # Refused because the client left: nothing is written, so nothing is pressed.
            self.assertEqual(send("drag", can_reply=lambda: False, **drag)["error"], "control-unavailable")
            self.assertEqual(control.read_bytes(), b"")
            writes, write = [], os.write
            with patch("desktop_stdio.os.write", side_effect=lambda fd, data: writes.append(data) or write(fd, data)):
                self.assertTrue(send("double-click")["queued"])
                self.assertTrue(send("drag", **drag)["queued"])
            self.assertEqual(writes, [b"POINTER double-click:8192x16384\n", b"POINTER drag:8192x16384:24576x16384\n"])
            # A cut line has no newline and nothing may complete it.
            with patch("desktop_stdio.os.write", side_effect=lambda fd, data: write(fd, data[:20])):
                self.assertEqual(send("drag", **drag)["error"], "unconfirmed")
            for command, extra in (("click", {}), ("drag", drag)):
                self.assertEqual(send(command, **extra)["error"], "unconfirmed")
            self.assertEqual(control.read_bytes(), b"".join(writes) + writes[1][:20])

    def test_stdio_key_only_queues_one_named_tap_per_request(self):
        child = self.with_frame(args=("--allow-input",))
        run, = self.root.glob("linux.*")
        control = run / "input.ctl"
        for key in ("", "Enter", "down:ctrl", "ctrl+alt+delete", "text-hex:61", "enter,tab", "enter\nRESET",
                    "left*2", "a", "alt", "f1", "POWERBUTTON", None, True, 1, ["enter"], {},
                    # Virtual terminals, session kill, SysRq, closing windows or shells, holds and other spellings.
                    "ctrl+alt+f3", "ctrl+alt+backspace", "alt+printscreen", "printscreen", "win", "win+l", "alt+f4", "ctrl+d",
                    "ctrl", "down:ctrl+c", "up:ctrl+c", "Ctrl+C", " ctrl+c", "ctrl+c,enter", "ctrl+shift+c", "ctrl+alt+c"):
            self.assertFalse(self.reply(child, json.dumps(dict(command="key", key=key)).encode())["ok"], key)
        for bad in (b'{"command":"key","key":"enter","repeat":2}', b'{"command":"key","key":"esc","key":"enter"}',
                    b'{"command":"key","key":"enter","path":"disk"}', b'{"command":"key","key":"enter","focus":true}',
                    b'[{"command":"key","key":"enter"}]', b' ' * 5000 + b'{"command":"key","key":"enter"}'):
            self.assertFalse(self.reply(child, bad)["ok"], bad[:80])
        tap = b'{"command":"key","key":"enter"}'
        with control.open("ab") as writer:
            fcntl.flock(writer, fcntl.LOCK_EX)
            self.assertEqual(self.reply(child, tap)["error"], "control-unavailable")
        self.assertEqual(control.read_bytes(), b"")
        keys = ("enter", "esc", "space", "tab", "left", "right", "up", "down", "backspace", "delete", "home", "end",
                "pageup", "pagedown", "ctrl+a", "ctrl+c", "ctrl+l", "ctrl+s", "ctrl+v", "ctrl+z", "alt+tab", "shift+tab")
        for key in keys:
            self.assertEqual(self.reply(child, json.dumps(dict(command="key", key=key)).encode()),
                             {"ok": True, "queued": True})
        button = b'{"command":"request-power-button"}'
        self.assertTrue(self.reply(child, button)["requested"])
        self.assertEqual(self.reply(child, button)["error"], "already-requested")
        expected = "".join(f"KEY {key}\n" for key in keys).encode() + b"POWERBUTTON\n"
        self.assertEqual(control.read_bytes(), expected)
        control.rename(self.root / "original")
        control.touch()
        self.assertEqual(self.reply(child, tap)["error"], "control-unavailable")
        self.assertEqual(control.read_bytes(), b"")
        self.assertEqual((self.root / "original").read_bytes(), expected)
        (self.root / "done").touch()
        self.assertEqual(child.wait(timeout=5), 0)

    def test_stdio_text_queues_one_bounded_ascii_line_and_counts_it(self):
        child = self.with_frame(args=("--allow-input",))
        run, = self.root.glob("linux.*")
        control = run / "input.ctl"

        def text(value, **extra):
            return self.reply(child, json.dumps(dict(command="text", text=value, **extra)).encode())

        for bad in ("", "a" * 33, "ls\n", "\t", "\x1b", "\x7f", "caf\u00e9", "\u3131", "\uff21", None, 7, True, ["ls"], {}):
            self.assertEqual(text(bad), {"ok": False, "error": "invalid-request"}, bad)
        self.assertFalse(text("ls", key="enter")["ok"])
        self.assertFalse(self.reply(child, b'{"command":"text"}')["ok"])
        self.assertFalse(self.reply(child, b'{"command":"key","text":"ls"}')["ok"])
        self.assertEqual(control.read_bytes(), b"")
        printable = "".join(map(chr, range(0x20, 0x7f)))
        chunks = [printable[i:i + 32] for i in range(0, 95, 32)] + ["RESET", " a,b*2 "]
        for chunk in chunks:
            self.assertEqual(text(chunk), {"ok": True, "queued": True, "charactersQueued": len(chunk)})
        lines = control.read_bytes().splitlines()
        # Hex keeps commas, spaces and command names from being parsed as probe syntax.
        self.assertTrue(all(line.startswith(b"KEY text-hex:") for line in lines))
        self.assertEqual([bytes.fromhex(line[13:].decode()).decode() for line in lines], chunks)
        (self.root / "done").touch()
        self.assertEqual(child.wait(timeout=5), 0)

    def test_text_needs_input_permission_and_is_never_replayed(self):
        with ExitStack() as files, patch.object(sys, "path", [str(LAUNCHER.resolve().parents[1]), *sys.path]):
            from desktop_socket import SocketConsole
            display, control = self.root / "display.fb", self.root / "input.ctl"
            console = SocketConsole(files, display, control, allow_click=True)
            child = Mock()
            child.poll.return_value = None
            display.write_bytes(struct.pack("<6IQ32x", 0x42564642, 1, 2, 1, 8, 0x34325258, 2) + bytes(8))

            def send(command, **args):
                return console.exchange(child, dict(command=command, sessionId=console.session, **args))

            def shot():
                return console.exchange(child, dict(command="screenshot"))["frameId"]

            frame = shot()
            self.assertEqual(send("text", text="ls")["error"], "invalid-request")
            self.assertTrue(send("click", frameId=frame, x=0, y=0)["queued"])  # A disabled action keeps the target.
            console.allow_input = True
            self.assertEqual(console.exchange(child, dict(command="text", text="ls"))["error"], "stale-session")
            frame = shot()
            self.assertEqual(send("text", text="ls")["charactersQueued"], 2)
            self.assertEqual(send("click", frameId=frame, x=0, y=0)["error"], "stale-frame")
            written = b"POINTER click:8192x16384\nKEY text-hex:6c73\n"
            gone = dict(command="text", sessionId=console.session, text="ls")  # The client left before the write.
            self.assertEqual(console.exchange(child, gone, can_reply=lambda: False)["error"], "control-unavailable")
            self.assertEqual(control.read_bytes(), written)
            with patch("os.write", return_value=3) as write:
                for _ in range(2):
                    self.assertEqual(send("text", text="ls"), {"ok": False, "error": "unconfirmed"})
                write.assert_called_once()
            self.assertEqual(control.read_bytes(), written)

    def test_stdio_short_tap_write_is_not_replayed_or_joined_to_another_command(self):
        with ExitStack() as files, patch.object(sys, "path", [str(LAUNCHER.resolve().parents[1]), *sys.path]):
            from desktop_stdio import Console
            console = Console(files, self.root / "display.fb", self.root / "input.ctl", allow_input=True)
            child = Mock()
            child.poll.return_value = None
            tap = b'{"command":"key","key":"enter"}'
            with patch("os.write", return_value=3) as write:
                for request in (tap, tap, b'{"command":"request-power-button"}'):
                    self.assertEqual(console.reply(child, request), {"ok": False, "error": "unconfirmed"})
                write.assert_called_once_with(console.control.fileno(), b"KEY enter\n")
            self.assertTrue(console.reply(child, b'{"command":"status"}')["running"])

    def test_stdio_taps_survive_a_full_queue_worth_of_prior_inputs(self):
        child = self.with_frame(args=("--allow-input",))
        tap = b'{"command":"key","key":"left"}'
        for _ in range(65):
            self.assertTrue(self.reply(child, tap)["queued"])
        self.assertTrue(self.reply(child, b'{"command":"request-power-button"}')["requested"])
        run, = self.root.glob("linux.*")
        self.assertEqual((run / "input.ctl").read_bytes(), b"KEY left\n" * 65 + b"POWERBUTTON\n")
        (self.root / "done").touch()
        self.assertEqual(child.wait(timeout=5), 0)

    def test_stdio_live_frame_and_pinned_channels(self):
        child = self.with_frame()
        run, = self.root.glob("linux.*")
        shot = b'{"command":"screenshot"}'
        full = self.reply(child, shot)
        self.assertEqual(full["metadata"]["width"], 2)
        self.assertEqual(full["metadata"]["scope"], "last-published-2d-frame")
        crop = self.reply(child, b'{"command":"screenshot","crop":[1,0,1,1]}')
        self.assertEqual(crop["metadata"]["cropX"], 1)
        png = base64.b64decode(crop["pngBase64"], validate=True)
        self.assertTrue(png.startswith(b"\x89PNG\r\n\x1a\n"))
        self.assertEqual(zlib.decompress(png.split(b"IDAT", 1)[1]), b"\0\x06\x05\x04")
        self.assertEqual(self.reply(child, b'{"command":"screenshot","crop":[2,0,1,1]}')["error"], "invalid-crop")
        self.assertEqual(self.reply(child, b'{"command":"screenshot","crop":[0,0,4096,2161]}')["error"], "too-large")
        with (run / "display.fb").open("r+b") as frame:
            frame.seek(24)
            frame.write(struct.pack("<Q", 3))  # Incomplete publication must not return pixels.
        self.assertEqual(self.reply(child, shot)["error"], "frame-unavailable")
        (run / "display.fb").write_bytes(b"truncated")
        self.assertFalse(self.reply(child, shot)["ok"])
        (self.root / "frame").replace(run / "display.fb")  # Valid bytes, different inode.
        self.assertFalse(self.reply(child, shot)["ok"])
        button = b'{"command":"request-power-button"}'
        control = run / "input.ctl"
        with control.open("ab") as writer:
            fcntl.flock(writer, fcntl.LOCK_EX)
            self.assertFalse(self.reply(child, button)["ok"])
        control.unlink()
        control.touch()
        self.assertFalse(self.reply(child, button)["ok"])
        self.assertEqual(control.read_bytes(), b"")
        (self.root / "done").touch()
        self.assertEqual(child.wait(timeout=5), 0)

    def test_screenshot_discards_pixels_if_probe_exits_during_capture(self):
        with ExitStack() as files, patch.object(sys, "path", [str(LAUNCHER.resolve().parents[1]), *sys.path]):
            from desktop_stdio import Console
            from vmctl_frame import capture
            display = self.root / "display.fb"
            console = Console(files, display, self.root / "input.ctl")
            display.write_bytes(struct.pack("<6IQ32x", 0x42564642, 1, 2, 1, 8, 0x34325258, 2) + bytes(8))
            child = files.enter_context(subprocess.Popen(
                [sys.executable, "-B", "-c", "import sys; sys.stdin.read(); sys.exit(23)"], stdin=subprocess.PIPE))
            shot = b'{"command":"screenshot"}'
            self.assertTrue(console.reply(child, shot)["ok"])

            def exit_during_capture(*args, **kwargs):
                image = capture(*args, **kwargs)
                child.stdin.close()
                self.assertEqual(child.wait(timeout=5), 23)
                return image

            with patch("desktop_stdio.capture", exit_during_capture):
                self.assertEqual(console.reply(child, shot), {"ok": False, "error": "exited"})

    def test_stdio_progress_keeps_a_large_screenshot_connected(self):
        child = self.with_frame(512, 512, os.urandom(512 * 512 * 4))
        child.stdin.write(b'{"command":"screenshot"}\n')
        reply = bytearray()
        # Consume a large reply over more than two seconds without stalling.
        for _ in range(5):
            self.assertTrue(select.select([child.stdout], [], [], 3)[0])
            reply.extend(child.stdout.read(16384))
            time.sleep(0.45)
        (self.root / "done").touch()
        output, errors = child.communicate(timeout=6)
        self.assertEqual(child.returncode, 0, errors)
        image, event = (reply + output).splitlines()
        self.assertTrue(json.loads(image)["ok"])
        self.assertTrue(json.loads(event)["cleanPowerOff"])

    def test_stdio_blocked_screenshot_reader_does_not_hold_cleanup(self):
        child = self.with_frame(512, 512, os.urandom(512 * 512 * 4))
        child.stdin.write(b'{"command":"screenshot"}\n')
        self.assertTrue(select.select([child.stdout], [], [], 5)[0])
        self.assertIn(b'"pngBase64":', child.stdout.read(512))
        (self.root / "done").touch()
        self.assertEqual(child.wait(timeout=6), 0)  # Deliberately never drain the pipe before exit.
        run, = self.root.glob("linux.*")
        self.assertEqual({p.name for p in run.iterdir()}, {"run.log", "serial.log"})

    def test_stdio_reaps_with_partial_input_and_checks_terminal_report(self):
        for report, status in [(REPORT.replace("PSCI 0x84000008 (system off)", "watchdog"), 1),
                               (REPORT + "exit 7\n", 7)]:
            child = self.stdio("sleep 0.15\n" + report)
            child.stdin.write(b'{"command":"request-power-button"}')  # no newline, pipe stays open
            self.assertEqual(child.wait(timeout=5), status)
            self.assertFalse(json.loads(child.stdout.read())["cleanPowerOff"])

    def test_stdio_signal_after_eof_still_stops_and_reaps(self):
        child = self.with_frame(args=("--allow-input",))
        self.assertEqual(self.reply(child, b'{"command":"key","key":"tab"}'), {"ok": True, "queued": True})
        child.stdin.write(b'{"command":"key","key":"enter"}')  # No LF: EOF must discard it.
        child.stdin.close()
        child.stdin = None  # Python 3.9 communicate() would flush the closed pipe in cleanup.
        with self.assertRaises(subprocess.TimeoutExpired):
            child.wait(timeout=0.25)
        run, = self.root.glob("linux.*")
        self.assertEqual((run / "input.ctl").read_bytes(), b"KEY tab\n")
        child.terminate()
        self.assertEqual(child.wait(timeout=5), 143)
        self.assertEqual(child.stdout.read(), b"")
        self.assertEqual({p.name for p in run.iterdir()}, {"run.log", "serial.log"})

    def test_stdio_and_viewer_are_exclusive_before_launch(self):
        child = self.stdio(REPORT, "--viewer", "not-a-viewer")
        output, errors = child.communicate(timeout=5)
        self.assertEqual(child.returncode, 2)
        self.assertIn(b"--viewer", errors)
        self.assertFalse(output)
        self.assertFalse(list(self.root.glob("linux.*")))

    def test_socket_drops_disconnected_input_but_replies_to_half_closed_clients(self):
        with ExitStack() as files, patch.object(sys, "path", [str(LAUNCHER.resolve().parents[1]), *sys.path]):
            from desktop_socket import SocketConsole
            from vmctl_frame import dimensions
            display, control = self.root / "display.fb", self.root / "input.ctl"
            console = SocketConsole(files, display, control, allow_input=True, allow_click=True)
            child = Mock()
            child.poll.return_value = None
            display.write_bytes(struct.pack("<6IQ32x", 0x42564642, 1, 2, 1, 8, 0x34325258, 2) + bytes(8))
            frame = console.exchange(child, {"command": "screenshot"})["frameId"]

            def send(command, **args):
                client = files.enter_context(socket.socket(socket.AF_UNIX))
                client.settimeout(3)
                client.connect(str(self.root / "control.sock"))
                client.sendall(json.dumps(dict(command=command, sessionId=console.session, **args)).encode() + b"\n")
                return client

            # Queue complete lines before accept. A departed key client must not even clear the click target.
            send("key", key="enter").close()
            click = send("click", frameId=frame, x=0, y=0)
            power = send("request-power-button")
            power.shutdown(socket.SHUT_WR)

            def disconnect_during_check(*args, **kwargs):
                click.close()
                return dimensions(*args, **kwargs)

            deadline = time.monotonic() + 3
            child.poll.side_effect = lambda: 0 if console.power_attempted or time.monotonic() >= deadline else None
            with patch("desktop_socket.dimensions", side_effect=disconnect_during_check) as checked:
                console.serve(child)
            with power.makefile("rb") as stream:
                self.assertTrue(json.load(stream)["requested"])
            self.assertEqual(control.read_bytes(), b"POWERBUTTON\n")
            checked.assert_called_once()

    def test_control_socket_is_scoped_to_one_launch_and_survives_detach(self):
        probe = self.root / "probe"
        probe.write_text(PROBE + '''
touch ready
while [[ ! -e done && $SECONDS -lt 10 ]]; do sleep 0.05; done
[[ -e done ]]
cmp "$BRIDGEVM_INPUT_CONTROL" <(printf 'POWERBUTTON\\n')
''' + REPORT)
        probe.chmod(0o700)
        child = subprocess.Popen(
            [sys.executable, "-B", LAUNCHER.resolve(), "disk", "probe", ".", "--vars", "vars", "--control-socket"],
            cwd=self.root, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            for _ in range(250):
                if (self.root / "ready").exists() or child.poll() is not None:
                    break
                time.sleep(.02)
            self.assertIsNone(child.poll(), "Launcher exited before the probe was ready")
            run, = self.root.glob("linux.*")
            path = run / "control.sock"
            self.assertEqual(stat.S_IMODE(run.stat().st_mode), 0o700)
            self.assertTrue(path.is_socket())
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

            def exchange(raw):
                with socket.socket(socket.AF_UNIX) as conn:
                    conn.settimeout(4)
                    conn.connect(str(path))
                    conn.sendall(raw)
                    conn.shutdown(socket.SHUT_WR)
                    with conn.makefile('rb') as stream:
                        return stream.read()

            def request(command, **extra):
                line = json.dumps(dict(command=command, **extra)).encode() + b"\n"
                return json.loads(exchange(line))

            status = request("status")
            self.assertTrue(status["running"])
            session = status["sessionId"]
            self.assertRegex(session, r"^[a-f0-9]{32}$")
            button = "request-power-button"
            # Losing a client halfway through a line cannot commit an operation.
            exchange(json.dumps(dict(command=button, sessionId=session)).encode())
            self.assertFalse(request(button)["ok"])
            self.assertEqual(request(button, sessionId="wrong")["error"], "stale-session")
            self.assertFalse(request(button, sessionId=session, path="/tmp")["ok"])
            self.assertFalse(request("screenshot", path="/tmp")["ok"])
            self.assertEqual(request("status"), status)
            self.assertEqual((run / "input.ctl").read_bytes(), b"")
            self.assertTrue(request(button, sessionId=session)["requested"])
            self.assertEqual(request(button, sessionId=session)["error"], "already-requested")
            self.assertEqual(request("status"), status)
            (self.root / "done").touch()
            out, errors = child.communicate(timeout=8)
            self.assertEqual(child.returncode, 0, errors)
            self.assertIn(str(path).encode(), out)
            self.assertEqual({p.name for p in run.iterdir()}, {"run.log", "serial.log"})
        finally:
            if child.poll() is None:
                child.terminate()
            child.communicate(timeout=10)

    def test_audio_output_is_explicit_and_playback_only_in_each_session_mode(self):
        probe = self.root / "probe"
        probe.write_text(PROBE + "env | grep '^BRIDGEVM_HDA' | sort\n" + REPORT)
        probe.chmod(0o700)
        env = dict(os.environ, BRIDGEVM_HDA="yes", BRIDGEVM_HDA_COREAUDIO="yes", BRIDGEVM_HDA_MICROPHONE="1",
                   BRIDGEVM_HDA_CAPTURE_TEST_WAV="never.wav", BRIDGEVM_HDA_PCM_OUT="never.pcm",
                   BRIDGEVM_HDA_COREAUDIO_TEST_REBUILD_MS="1")
        for mode in ((), ("--viewer", "/usr/bin/true"), ("--stdio",), ("--control-socket",)):
            for audio in ((), ("--audio-output",)):
                with self.subTest(mode=mode, audio=audio), tempfile.TemporaryDirectory(prefix="") as scratch:
                    result = subprocess.run(
                        [sys.executable, "-B", LAUNCHER.resolve(), "disk", probe, scratch, "--vars", "vars",
                         "--no-network", *mode, *audio], cwd=self.root, env=env, stdin=subprocess.DEVNULL,
                        capture_output=True, text=True, timeout=10)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    run, = Path(scratch).glob("linux.*")
                    log = (run / "run.log").read_text().splitlines()
                    self.assertEqual([line for line in log if line.startswith("BRIDGEVM_HDA")],
                                     ["BRIDGEVM_HDA=1", "BRIDGEVM_HDA_COREAUDIO=1"] if audio else [])
                    self.assertEqual({p.name for p in run.iterdir()}, {"run.log", "serial.log"})
                    if "--stdio" in mode:
                        self.assertEqual(json.loads(result.stdout),
                                         {"event": "exit", "probeExitCode": 0, "cleanPowerOff": True})

    def test_resource_selection_and_network_device(self):
        self.launch('''[[ $BRIDGEVM_SMP_CPUS == 2 && $BRIDGEVM_RAM_MIB == 3072 ]] || exit 91
[[ $BRIDGEVM_VIRTIO_NET == 1 && $BRIDGEVM_VIRTIO_NET_BACKEND == nat ]] || exit 91
''' + REPORT)
        self.launch('''[[ $BRIDGEVM_SMP_CPUS == 4 && $BRIDGEVM_RAM_MIB == 4096 ]] || exit 91
[[ -z ${BRIDGEVM_VIRTIO_NET+set} && -z ${BRIDGEVM_VIRTIO_NET_BACKEND+set} ]] || exit 91
''' + REPORT, "--cpus", "4", "--memory-mib", "4096", "--no-network")

    def test_invalid_resources_rejected_before_clone(self):
        for option, value in (("--cpus", "0"), ("--cpus", "124"), ("--memory-mib", "127"), ("--memory-mib", "261377")):
            with self.subTest(option=option, value=value):
                # A missing disk would fail at clone time; argument validation must win first.
                result = subprocess.run([sys.executable, "-B", LAUNCHER.resolve(), "missing", "probe", ".", option, value],
                                        cwd=self.root, capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 2, result)
                self.assertIn(f"{option} must be between", result.stderr)
                self.assertFalse(list(self.root.glob("linux.*")))

    def test_desktop_and_opt_in_venus(self):
        self.assertTrue(self.launch(REPORT, "--venus-prefix", ".").startswith("fixture\n"))
        server = self.root / "libexec/virgl_render_server"
        icd = self.root / "share/vulkan/icd.d/MoltenVK_icd.json"
        for path in (server, icd, self.root / "lib/libvirglrenderer.dylib", self.root / "lib/libMoltenVK.dylib"):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        server.chmod(0o700)
        self.assertIn(f"{server} {icd}\n", self.launch(REPORT, "--venus-prefix", "."))

    def test_finder_locked_source_stays_locked(self):
        disk = self.root / "disk"
        os.chflags(disk, stat.UF_IMMUTABLE)
        self.addCleanup(os.chflags, disk, 0)
        self.launch(REPORT)
        self.assertTrue(disk.stat().st_flags & stat.UF_IMMUTABLE)

    def test_only_clean_guest_poweroff_succeeds(self):
        self.launch(REPORT.replace("PSCI 0x84000008 (system off)", "watchdog"), status=1)
        self.launch(REPORT + "exit 7\n", status=7)

    def test_managed_viewer_receives_both_paths_and_stops_before_cleanup(self):
        viewer = self.root / "my viewer"
        viewer.write_text('''#!/bin/bash
set -eu
[[ $1 == "${2%/*}/display.fb" && -f $2 ]] || exit 91
trap '[[ -f $2 ]] && touch reaped; exit' TERM
echo 'KEY enter' >> "$2"
while (( SECONDS < 6 )); do sleep 0.1; done
''')
        viewer.chmod(0o700)
        self.launch('''while [[ ! -s $BRIDGEVM_INPUT_CONTROL && $SECONDS -lt 4 ]]; do sleep 0.1; done
[[ $(<"$BRIDGEVM_INPUT_CONTROL") == 'KEY enter' ]] || exit 91
''' + REPORT, "--viewer", viewer.name)
        self.assertTrue((self.root / "reaped").exists())

    def test_launcher_stop_waits_for_probe_before_cleanup(self):
        log = self.launch('''trap 'test -f "$BRIDGEVM_NVME_DISK" && echo stopped; exit' TERM
kill -TERM "$PPID"
while (( SECONDS < 5 )); do sleep 0.1; done
''', status=143)
        self.assertIn("stopped", log)


if __name__ == "__main__":
    unittest.main()
