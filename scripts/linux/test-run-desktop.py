"""python3 scripts/linux/test-run-desktop.py — real APFS clones, no VM or guest media."""

import base64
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

from desktop_control import Console, GRANTS, capture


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
    [[ $BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB == 512 ]] || exit 91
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
                   BRIDGEVM_HDA_CAPTURE_TEST_WAV="never.wav", BRIDGEVM_HDA_PCM_OUT="never.pcm")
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


class Control(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="lnx ")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.child = Mock(poll=Mock(return_value=None))

    def console(self, *allow):
        console = Console(self.root / "display.fb", self.root / "input.ctl", allow)
        self.addCleanup(console.display.close)
        self.addCleanup(console.control.close)
        console.session = "session"
        self.publish(2)
        return console

    def publish(self, sequence, width=4, pixels=bytes(range(16))):
        header = struct.pack("<6IQ32x", 0x42564642, 1, width, 1, 16, 0x34325258, sequence)
        (self.root / "display.fb").write_bytes(header + pixels)

    def send(self, console, command, **args):
        return console.answer(self.child, json.dumps(dict(command=command, **args)))

    def act(self, console, command, **args):
        shot = self.send(console, "screenshot", **({"crop": args.pop("crop")} if "crop" in args else {}))
        return self.send(console, command, sessionId="session", frameId=shot["frameId"], **args)

    def written(self):
        return (self.root / "input.ctl").read_text().splitlines()

    def test_reads_the_published_frame(self):
        console = self.console()
        self.assertEqual(self.send(console, "frame-size")["metadata"]["width"], 4)
        shot = self.send(console, "screenshot", crop=[1, 0, 1, 1])
        self.assertEqual(shot["metadata"]["cropX"], 1)
        png = base64.b64decode(shot["pngBase64"])
        self.assertEqual(zlib.decompress(png.split(b"IDAT", 1)[1]), b"\0\x06\x05\x04")
        self.assertEqual(self.send(console, "screenshot", crop=[4, 0, 1, 1])["error"], "invalid-crop")
        for sequence in (0, 3):  # Nothing published yet, or a write in progress.
            self.publish(sequence)
            self.assertEqual(self.send(console, "screenshot")["error"], "frame-unavailable")

    def test_full_screenshot_includes_the_new_edge_after_resize(self):
        console = self.console("click")
        self.publish(4, width=3)

        def capture_after_resize(source, **options):
            self.publish(6, width=4)
            return capture(source, **options)

        with patch("desktop_control.capture", capture_after_resize):
            shot = self.send(console, "screenshot")
        png = base64.b64decode(shot["pngBase64"])
        self.assertEqual(struct.unpack_from(">2I", png, 16), (4, 1))
        self.assertEqual(shot["metadata"]["sourceWidth"], 4)
        self.send(console, "click", sessionId="session", frameId=shot["frameId"], x=3, y=0)
        self.assertEqual(self.written(), ["POINTER click:28672x16384"])

    def test_resize_rejects_a_reset_display_even_if_the_size_matches(self):
        console = self.console("resize")
        shot = self.send(console, "screenshot")
        self.publish(0)
        answer = self.send(console, "resize", sessionId="session", frameId=shot["frameId"], mode="1440x900")
        self.assertEqual(answer.get("error"), "frame-unavailable")
        self.assertEqual(self.written(), [])

    def test_each_action_needs_its_own_grant(self):
        actions = {"key": dict(key="enter"), "text": dict(text="ls"), "click": dict(x=0, y=0),
                   "drag": dict(x=0, y=0, toX=1, toY=0), "scroll": dict(x=0, y=0, direction="up"),
                   "resize": dict(mode="1440x900")}
        for grant in ("input", "click", "scroll", "resize"):
            console = self.console(grant)
            allowed = {command for command, args in actions.items() if self.act(console, command, **args)["ok"]}
            self.assertEqual(allowed, {c for c in actions if GRANTS[c] == grant})
            reply = self.send(console, "status", includePermissions=True)
            self.assertEqual([k for k, v in reply["launcherPermissions"].items() if v], [grant])

    def test_keys_and_text(self):
        console = self.console("input")
        self.assertTrue(self.act(console, "key", key="ctrl+c")["queued"])
        self.assertEqual(self.act(console, "text", text="a b ")["charactersQueued"], 4)
        for text in ("", "a" * 33, "ls\n", "caf\u00e9", 7):
            self.assertEqual(self.act(console, "text", text=text)["error"], "invalid-request")
        self.assertFalse(self.act(console, "key", key="enter\nRESET")["ok"])
        self.assertFalse(self.send(console, "key", key="enter", sessionId="another launch")["ok"])
        self.assertEqual(self.written(), ["KEY ctrl+c", "KEY text-hex:61206220"])

    def test_pointer_lands_on_the_pixel_in_the_returned_image(self):
        console = self.console("click", "scroll", "resize")
        self.act(console, "click", x=0, y=0)
        self.act(console, "double-click", x=1, y=0, crop=[2, 0, 2, 1])
        self.act(console, "drag", x=0, y=0, toX=3, toY=0)
        self.act(console, "scroll", x=0, y=0, direction="down")
        self.act(console, "resize", mode="1440x900")
        self.assertEqual(self.written(), [
            "POINTER click:4096x16384", "POINTER double-click:28672x16384", "POINTER drag:4096x16384:28672x16384",
            "POINTER scroll:-1@4096x16384", "RESIZE 1440x900"])
        for bad in (dict(x=2, y=0), dict(x=-1, y=0), dict(x=True, y=0), dict(x=0)):
            self.assertEqual(self.act(console, "click", crop=[2, 0, 2, 1], **bad)["error"], "invalid-request")

    def test_a_target_works_once_and_only_while_its_image_is_unchanged(self):
        console = self.console("click", "input")
        shot = self.send(console, "screenshot", crop=[1, 0, 2, 1])
        click = dict(sessionId="session", frameId=shot["frameId"], x=0, y=0)
        self.publish(4, pixels=b"\xff" + bytes(range(1, 16)))  # Outside the crop.
        self.assertTrue(self.send(console, "click", **click)["ok"])
        self.assertEqual(self.send(console, "click", **click)["error"], "stale-frame")
        for change in (lambda: self.publish(6, pixels=bytes(16)),  # Repainted inside the crop.
                       lambda: self.publish(8, width=3),
                       lambda: self.send(console, "key", key="tab", sessionId="session"),
                       lambda: self.send(console, "screenshot")):
            self.publish(4)
            click["frameId"] = self.send(console, "screenshot", crop=[1, 0, 2, 1])["frameId"]
            change()
            self.assertEqual(self.send(console, "click", **click)["error"], "stale-frame")
        self.assertEqual(self.written(), ["POINTER click:12288x16384", "KEY tab", ])

    def test_socket_skips_a_departed_client_and_answers_a_half_closed_one(self):
        console = self.console("input")
        path = self.root / "control.sock"
        console.listen(path)

        def send(**request):
            client = socket.socket(socket.AF_UNIX)
            self.addCleanup(client.close)
            client.settimeout(3)
            client.connect(str(path))
            client.sendall(json.dumps(dict(sessionId=console.session, **request)).encode() + b"\n")
            return client

        send(command="key", key="enter").close()
        power = send(command="request-power-button")
        power.shutdown(socket.SHUT_WR)
        self.child.poll.side_effect = lambda: 0 if console.power_pressed else None
        console.serve_socket(self.child)
        self.assertEqual(self.written(), ["POWERBUTTON"])


if __name__ == "__main__":
    unittest.main()
