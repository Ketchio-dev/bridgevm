#!/usr/bin/env python3
"""Exercise CLI correlation, failed-run protection and real framebuffer bytes."""
import io
import base64
from contextlib import ExitStack
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import struct
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import vmctl
from vmctl_frame import CropError, NoChange, capture

QUERY = vmctl.query  # Run replaces it.


def frame(sequence=2, width=2, stride=12):
    header = bytearray(64)
    struct.pack_into("<6IQ", header, 0, 0x42564642, 1, width, 1, stride, 0x34325258, sequence)
    return bytes(header) + b"\x00\x00\xff\x00\xff\x00\x00\x00PAD!"


class FrameTests(unittest.TestCase):
    def png_rows(self, png):
        at, data = 8, b""
        while at < len(png):
            length = struct.unpack_from(">I", png, at)[0]
            if png[at + 4:at + 8] == b"IDAT":
                data += png[at + 8:at + 8 + length]
            at += 12 + length
        return zlib.decompress(data)

    def test_real_png_colors_and_stride(self):
        png, result = capture(io.BytesIO(frame()))
        self.assertEqual(self.png_rows(png), b"\x00\xff\x00\x00\x00\x00\xff")
        self.assertEqual(result, dict(width=2, height=1, sequence=2, scope="last-published-2d-frame"))

    def test_crop_uses_top_left_origin_and_excludes_stride_padding(self):
        header = struct.pack("<6IQ32x", 0x42564642, 1, 3, 3, 16, 0x34325258, 8)
        # XRGB8888 bytes: B,G,R,X. Both row padding and the excluded column must stay out.
        pixels = b"".join(b"skip" + bytes(range(i, i + 8)) + b"PAD!" for i in (0, 10, 20))
        png, result = capture(io.BytesIO(header + pixels), crop=(1, 1, 2, 2))
        self.assertEqual(struct.unpack_from(">II", png, 16), (2, 2))
        self.assertEqual(self.png_rows(png), bytes([0, 12, 11, 10, 16, 15, 14, 0, 22, 21, 20, 26, 25, 24]))
        self.assertEqual(result, dict(width=2, height=2, sequence=8, scope="last-published-2d-frame",
                                      sourceWidth=3, sourceHeight=3, cropX=1, cropY=1))
        _, result = capture(io.BytesIO(header + pixels), crop=(1, 1, 2, 2), include_digest=True)
        rgb = bytes([12, 11, 10, 16, 15, 14, 22, 21, 20, 26, 25, 24])
        self.assertEqual(result["rgbDigest"], hashlib.sha256(rgb).hexdigest())

    def test_digest_is_visible_rgb_and_first_sample_can_already_differ(self):
        source = io.BytesIO(frame())
        png, original = capture(source, include_digest=True)
        self.assertEqual(original["rgbDigest"], hashlib.sha256(b"\xff\0\0\0\0\xff").hexdigest())
        self.assertEqual(png, capture(source)[0])
        source.getbuffer()[64] = 7
        with patch("vmctl_frame.time.sleep", side_effect=AssertionError("missed first sample")):
            png, changed = capture(source, after_digest=original["rgbDigest"], expected_size=(2, 1), include_digest=True)
        self.assertEqual(self.png_rows(png), b"\0\xff\0\x07\0\0\xff")
        self.assertEqual(changed["rgbDigest"], hashlib.sha256(self.png_rows(png)[1:]).hexdigest())

    def test_wait_skips_repeated_sequence_and_ignores_x_padding_and_pixels_outside_crop(self):
        class Source(io.BytesIO):
            pixel_reads = 0

            def read(self, count=-1):
                if self.tell() >= 64:
                    self.pixel_reads += 1
                return super().read(count)

        for crop in (None, (0, 0, 1, 1)):
            source = Source(frame())
            baseline = capture(io.BytesIO(frame()), crop=crop, include_digest=True)[1]["rgbDigest"]
            now = 0

            def publish(delay):
                nonlocal now
                self.assertGreater(delay, 0)
                self.assertLessEqual(delay, 0.025 - now)
                if not now:
                    data = source.getbuffer()
                    data[67], data[72] = 99, 88  # X byte and stride padding
                    if crop:
                        data[68] = 77  # second pixel
                    struct.pack_into("<Q", data, 24, 4)
                now += delay

            with self.subTest(crop=crop), patch("vmctl_frame.time.monotonic", side_effect=lambda: now), \
                    patch("vmctl_frame.time.sleep", side_effect=publish), patch("vmctl_frame.zlib.compress") as compress:
                with self.assertRaisesRegex(NoChange, "Timed out"):
                    capture(source, 0.025, crop=crop, after_digest=baseline, expected_size=(2, 1))
                compress.assert_not_called()
                self.assertEqual(source.pixel_reads, 2, "only one read per publication")

    def test_wait_rechecks_full_size_even_when_the_crop_still_fits(self):
        source = io.BytesIO(frame())
        crop = (0, 0, 1, 1)
        baseline = capture(source, crop=crop, include_digest=True)[1]["rgbDigest"]

        def resize(_):
            source.getbuffer()[:64] = frame(sequence=4, width=1)[:64]

        with patch("vmctl_frame.time.sleep", side_effect=resize):
            with self.assertRaisesRegex(CropError, "size changed") as error:
                capture(source, crop=crop, after_digest=baseline, expected_size=(2, 1))
            self.assertNotIsInstance(error.exception, NoChange)

    def test_writer_busy_after_matching_sample_is_not_no_change(self):
        source = io.BytesIO(frame())
        ref = capture(source, include_digest=True)[1]["rgbDigest"]
        now = 0

        def writing(delay):
            nonlocal now
            now += delay
            struct.pack_into("<Q", source.getbuffer(), 24, 3)

        with patch("vmctl_frame.time.monotonic", side_effect=lambda: now), patch("vmctl_frame.time.sleep", side_effect=writing):
            with self.assertRaises(CropError) as error:
                capture(source, 0.02, after_digest=ref)
            self.assertNotIsInstance(error.exception, NoChange)

    def test_wait_without_a_stable_sample_is_not_no_change(self):
        with patch("vmctl_frame.time.monotonic", side_effect=[0, 0, 1, 1, 1]):
            with self.assertRaises(CropError) as error:
                capture(io.BytesIO(frame(3)), 1, after_digest="0" * 64)
        self.assertNotIsInstance(error.exception, NoChange)

    def test_wait_ignores_a_torn_change_then_returns_the_settled_crop(self):
        class Source(io.BytesIO):
            def read(self, count=-1):
                data = super().read(count)
                if self.tell() == 68 and data[0] == 1:
                    self.getbuffer()[64] = 2
                    struct.pack_into("<Q", self.getbuffer(), 24, 5)
                return data

        source = Source(frame())
        publications = iter((4, 6))

        def publish(_):
            sequence = next(publications)
            if sequence == 4:
                source.getbuffer()[64] = 1
            struct.pack_into("<Q", source.getbuffer(), 24, sequence)

        with patch("vmctl_frame.time.sleep", side_effect=publish):
            png, result = capture(source, crop=(0, 0, 1, 1), expected_size=(2, 1),
                                  after_digest=hashlib.sha256(b"\xff\0\0").hexdigest())
        self.assertEqual(self.png_rows(png), b"\0\xff\0\x02")
        self.assertEqual(result["sequence"], 6)
        self.assertNotIn("rgbDigest", result)

    def test_crop_is_rechecked_after_resize_during_pixel_read(self):
        class ShrinkingFrame(io.BytesIO):
            def read(self, count=-1):
                if self.tell() >= 64:
                    self.getbuffer()[:64] = frame(sequence=4, width=1)[:64]
                return super().read(count)

        with self.assertRaisesRegex(ValueError, "outside"):
            capture(ShrinkingFrame(frame()), crop=(1, 0, 1, 1))

    def test_dimensions_rechecks_a_resize_without_reading_pixels(self):
        class ResizingFrame(io.BytesIO):
            def read(self, count=-1):
                if self.tell() + count > 64 or count < 0:
                    raise AssertionError("unexpected pixel read")
                data = super().read(count)
                if count == 64:
                    self.getbuffer()[:64] = frame(sequence=4, width=1)[:64]
                return data

        self.assertEqual(vmctl.dimensions(ResizingFrame(frame())), (1, 1))
        for data in (frame()[:-1], frame(stride=4), frame(width=20000)):
            with self.assertRaises(ValueError):
                vmctl.dimensions(io.BytesIO(data))

    def test_retries_changed_sequence_instead_of_saving_torn_pixels(self):
        class ChangingFrame(io.BytesIO):
            changed = False

            def read(self, count=-1):
                if self.tell() == 64 and not self.changed:
                    self.changed = True
                    self.seek(0)
                    self.write(frame(sequence=4))
                    self.seek(64)
                return super().read(count)

        _, result = capture(ChangingFrame(frame()))
        self.assertEqual(result["sequence"], 4)

    def test_retries_transient_geometry_during_resize(self):
        class ResizingFrame(io.BytesIO):
            changed = False

            def read(self, count=-1):
                if self.tell() == 0 and not self.changed:
                    self.changed = True
                    # The writer changed the width before the reader saw the matching stride.
                    mixed = bytearray(frame(sequence=3))
                    struct.pack_into("<I", mixed, 8, 4)
                    self.write(frame(sequence=4))
                    self.seek(64)
                    return mixed[:64]
                return super().read(count)

        _, result = capture(ResizingFrame(frame()))
        self.assertEqual(result["sequence"], 4)

    def test_rejects_truncated_and_hostile_geometry(self):
        for data in (frame()[:-5], frame(width=20000)):
            with self.assertRaises(ValueError):
                capture(io.BytesIO(data))
        # The requested first pixel is present, but the publication is incomplete.
        with self.assertRaisesRegex(ValueError, "Incomplete framebuffer pixels"):
            capture(io.BytesIO(frame()[:-5]), crop=(0, 0, 1, 1))


def b64(text):
    return base64.b64encode(text.encode()).decode()


class Run(unittest.TestCase):
    """vmctl.main against synthetic app status, control files and run log of one VM."""
    CAPS = "BVINPUT_CAPS {} 3 TEXTINPUT KEYINPUT POINTERINPUT 65536"

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.logs = self.root / "logs/hvf"
        self.logs.mkdir(parents=True)
        (self.root / "metadata").mkdir()
        self.log, self.ctl, self.display = self.logs / "run.log", self.root / "metadata/hvf.ctl", self.logs / "display.fb"
        self.log.touch()
        self.ctl.touch()
        self.display.write_bytes(frame())
        self.vmm = self.logs / "input.ctl"
        self.vmm.touch()
        self.session = dict(ownership="owned", configurationMatch="same", connectionState="connected",
                            guestServiceStarted=True, ownedProcess=dict(token="run", processID=os.getpid()))
        self.sent = []
        self.on_status = lambda count: None
        self.now, self.statuses = 0, 0
        for name, value in dict(query=self.query, time=SimpleNamespace(monotonic=lambda: self.now, sleep=self.sleep)).items():
            replaced = patch.object(vmctl, name, value)
            replaced.start()
            self.addCleanup(replaced.stop)

    def query(self, options, command, timeout):
        self.assertGreater(timeout, 0)
        if command == "inspect":
            return {"records": [{"backendKind": "hvf-engine", "bundlePath": str(self.root)}]}
        self.statuses += 1
        self.on_status(self.statuses)
        return {"appInstanceID": "app", "sessions": [self.session]}

    def write(self, text):
        with self.log.open("a", newline="") as log:
            log.write(text)

    def sleep(self, delay):
        """Windows answers while vmctl sleeps: answer(command) returns (exit code, output) or writes the log itself."""
        self.now += delay
        lines = self.ctl.read_text().splitlines() + self.vmm.read_text().splitlines()
        for command in lines[len(self.sent):]:
            self.sent.append(command)
            reply = self.answer(command)
            if reply:
                verb, *rest = command.split()
                label = f"{verb} {rest[0]}" if verb in ("KEYINPUT", "TEXTINPUT", "POINTERINPUT") else command
                if verb == "RESIZE":
                    label = "DISPLAYMODE " + rest[0].replace("x", " ")
                output = "".join(f"| {line}\n" for line in reply[1].split("\n"))
                self.write(f"BVAGENT CMD {label} exit={reply[0]}\n{output}BVAGENT END {label}\n")

    def answer(self, command):
        self.fail("unexpected guest command")

    def result(self, *args, status=0, stdin=b""):
        with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(stdin), encoding="utf-8")), \
                patch("sys.stdout", new=io.StringIO()) as out, patch("sys.stderr", new=io.StringIO()) as err:
            self.assertEqual(vmctl.main([args[0], "--timeout", "5", "work", *map(str, args[1:]), "--json"]), status, out.getvalue())
        self.assertEqual(err.getvalue(), "")
        value = json.loads(out.getvalue())  # One object on one line.
        self.assertEqual([value.pop(k) for k in ("schema", "vm", "command", "ok", "exitCode")],
                         ["bridgevm.vmctl.v1", "work", args[0], status == 0, status])
        return value

    def with_windows(self, reply):
        def answer(command):
            if not command.startswith("WINLIST "):
                return reply(command)
            self.write(f"BVAGENT {command} WIN 7 9 0 0 4 4 QQ== fg=1\nBVAGENT {command} WINEND\n")
        return answer

    def verbs(self):
        return [command.split()[0] for command in self.ctl.read_text().splitlines()]


class NativeCommandTests(unittest.TestCase):
    def test_native_commands_pass_through_once_with_their_exit_code(self):
        for args in (["list"], ["restart", "work", "--json"], ["pause", "개발-vm", "--json"], ["status", "--help"], ["set", "work", "cpus=3", "memory-mib=4096"],
                     ["set", "work", "name=개발 = 2 / Work", "--json"],
                     ["backup-verify", "/Backups/Windows Arm", "--json"],
                     ["snapshot-verify", "work", "--snapshot", "20261112-120000.snapshot", "--json"],
                     ["snapshot-export", "work", "/backup", "--snapshot", "20261112-120000.snapshot", "--json"],
                     ["data-disk-list", "work", "--json"], ["data-disk-export", "work", "data-2.raw", "/Mac copies"],
                     ["snapshot-create", "work", "--name", "업데이트 전", "--json"],
                     ["snapshot-live", "work", "--name", "Open apps", "--json"],
                     ["snapshot-rename", "work", "--snapshot", "20261112-120000.snapshot", "--name", "", "--json"],
                     ["create-linux", "Fedora", "--iso", "/media/linux arm64.iso", "--disk-gib", "32", "--json"],
                     ["import-linux", "Fedora", "--disk", "/media/test disk.raw", "--location", "/external/VM files", "--no-clipboard", "--json"],
                     ["import-windows", "Test VM", "--disk", "/media/my disk.raw", "--vars", "/media/vars.fd", "--json"]):
            with self.subTest(args=args), patch.object(vmctl.subprocess, "run", return_value=SimpleNamespace(returncode=23)) as run:
                self.assertEqual(vmctl.main(["--bridgevm", "bridgevm", "--library", "/VM library", *args]), 23)
                run.assert_called_once_with(["bridgevm", "app", "--library", "/VM library", *args])

    def test_missing_native_cli_reports_how_to_select_it_without_printing_paths(self):
        with tempfile.TemporaryDirectory() as folder, patch("sys.stderr", io.StringIO()) as err, \
                patch("sys.stdout", io.StringIO()) as out:
            missing = str(Path(folder) / "bridgevm")
            self.assertEqual(vmctl.main(["--bridgevm", missing, "status", "work", "--json"]), 1)
            self.assertIn("--bridgevm", err.getvalue())
            self.assertNotIn(folder, err.getvalue())
            self.assertEqual(out.getvalue(), "")

    def test_an_empty_library_never_selects_the_default_library(self):
        # e.g. an unset shell variable in --library "$TEST_LIBRARY". The native CLI rejects "".
        with patch.object(vmctl.subprocess, "run", return_value=SimpleNamespace(returncode=2)) as run:
            self.assertEqual(vmctl.main(["--library=", "stop", "work"]), 2)
            self.assertEqual(run.call_args.args[0][1:4], ["app", "--library", ""])

    def test_usage_errors_exit_2_before_anything_runs(self):
        for args in (["exec", "--", "-h"], ["wait-guest", "--", "--json"], ["--library", "/A", "--library=/B", "pause", "dev"],
                     ["text", "work"], ["text", "work", "literal", "--stdin"]):
            with self.subTest(args=args), patch.object(vmctl.subprocess, "run") as run, patch("sys.stderr", io.StringIO()):
                with self.assertRaises(SystemExit) as raised:
                    vmctl.main(args)
                self.assertEqual(raised.exception.code, 2)
                run.assert_not_called()
        options = vmctl.parser().parse_args(["text", "--json", "pause", "--", "--stdin"])
        self.assertEqual((options.vm, options.json, options.stdin, options.value), ("pause", True, False, "--stdin"))

    def test_a_failed_query_says_what_the_plain_command_says_but_json_stays_private(self):
        failed = SimpleNamespace(returncode=1, stdout='{"unavailableReason" : "ownerUnavailable"}', stderr="")
        plain = SimpleNamespace(returncode=1, stdout="BridgeVM isn't open. Open BridgeVM, then try again.\n", stderr="")
        with patch.object(vmctl.subprocess, "run", side_effect=[failed, plain]), patch("sys.stderr", io.StringIO()) as err:
            self.assertEqual(vmctl.main(["key", "work", "enter"]), 1)
        self.assertEqual(err.getvalue(), "vmctl: BridgeVM isn't open. Open BridgeVM, then try again.\n")
        failed.stderr = "/private/path"
        with patch.object(vmctl.subprocess, "run", return_value=failed) as run, patch("sys.stdout", io.StringIO()) as out:
            self.assertEqual(vmctl.main(["key", "work", "enter", "--json"]), 1)
        run.assert_called_once()
        self.assertNotIn("private", out.getvalue())


class SessionTests(Run):
    def test_wait_guest_only_polls_status_until_service_start_not_just_hello(self):
        self.session.update(connectionState="booting", guestServiceStarted=False)
        self.on_status = lambda count: self.session.update(connectionState="connected", guestServiceStarted=count > 2)
        self.assertIn("service started", self.result("wait-guest")["output"])
        self.assertEqual((self.statuses, self.ctl.read_text()), (3, ""))

    def test_wait_guest_after_boot_ignores_the_still_ready_boot_before_the_restart(self):
        states = [dict(guestBoot=4, guestServiceStarted=True), dict(guestServiceStarted=True),  # No boot between helpers.
                  dict(guestBoot=5, guestServiceStarted=False), dict(guestBoot=5, guestServiceStarted=True)]
        original = self.session
        self.on_status = lambda count: setattr(self, "session", original | states[min(count, len(states)) - 1])
        for guest, message in (("windows", "service started"), ("linux", "qemu-guest-agent ready")):
            record = dict(backendKind="hvf-engine", guestOS=guest, bundlePath=str(self.root))
            with self.subTest(guest=guest), patch.object(vmctl, "saved_record", return_value=record):
                self.statuses = 0
                self.assertIn(message, self.result("wait-guest", "--after-boot", 4)["output"])
                self.assertEqual(self.statuses, 4)
                self.statuses = 0
                self.assertIn(message, self.result("wait-guest")["output"])
                self.assertEqual(self.statuses, 1)
        self.on_status = lambda count: setattr(self, "session", original | states[0])
        self.assertIn("restart isn't confirmed", self.result("wait-guest", "--after-boot", 4, status=1)["error"])
        self.on_status = lambda count: setattr(self, "session", original | states[2])
        self.assertIn("Guest Tools hasn't started", self.result("wait-guest", "--after-boot", 4, status=1)["error"])
        self.assertEqual(self.ctl.read_text(), "")

    def test_wait_guest_stops_on_replacement_pause_exit_or_loss_of_ownership(self):
        process = dict(self.session["ownedProcess"])
        original = dict(self.session, guestServiceStarted=False)
        for change, message in [(dict(ownedProcess=dict(process, token="new")), "started again"),
                                (dict(paused=True, suspending=True), "suspended"), (dict(paused=True), "Resume"),
                                (dict(driveDisconnected=True), "disconnected"),
                                (dict(lastOwnedExit=dict(process=process)), "Check its status"),
                                (dict(ownership="attached-observation"), "Start it, or shut it down"),
                                (dict(configurationMatch="different"), "settings changed")]:
            self.statuses = 0
            self.on_status = lambda count: setattr(self, "session", original if count == 1 else dict(original, **change))
            with self.subTest(change=change):
                self.assertIn(message, self.result("wait-guest", status=1)["error"])

    def native_status(self, *replies):
        """Answer the real query: a session, a failure's reason, or None for no answer in time. The last one repeats."""
        def run(args, *, timeout, **_):
            if "inspect" in args:
                record = dict(backendKind="hvf-engine", bundlePath=str(self.root))
                return SimpleNamespace(returncode=0, stdout=json.dumps(dict(records=[record])), stderr="")
            if "--json" not in args:
                return SimpleNamespace(returncode=1, stdout="BridgeVM didn’t answer.\n", stderr="")
            reply = replies[min(self.statuses, len(replies) - 1)]
            self.statuses += 1
            if reply is None:
                self.now += timeout
                raise vmctl.subprocess.TimeoutExpired(args, timeout)
            failed = isinstance(reply, str)
            report = dict(complete=False, unavailableReason=reply, sessions=[]) if failed else dict(
                appInstanceID="app", sessions=[reply])
            return SimpleNamespace(returncode=int(failed), stdout=json.dumps(report), stderr="")

        self.statuses = self.now = 0
        stack = ExitStack()
        stack.enter_context(patch.object(vmctl, "query", QUERY))
        stack.enter_context(patch.object(vmctl.subprocess, "run", run))
        return stack

    def test_wait_guest_keeps_waiting_while_the_app_is_too_busy_to_answer(self):
        for reason in ("transportFailure", "timedOut"):
            with self.subTest(reason=reason), self.native_status(reason, self.session):
                self.assertIn("service started", self.result("wait-guest")["output"])
                self.assertEqual(self.statuses, 2)
        with self.native_status("timedOut", self.session), patch("sys.stdout", io.StringIO()) as out:
            self.assertEqual(vmctl.main(["wait-guest", "work"]), 0)
            self.assertIn("service started", out.getvalue())

    def test_wait_guest_ends_with_its_own_advice_when_the_last_status_is_cut_short(self):
        starting = dict(self.session, guestServiceStarted=False, guestBoot=4)
        for args, message in (((), "Guest Tools hasn't started"), (("--after-boot", 4), "restart isn't confirmed")):
            with self.subTest(args=args), self.native_status(starting, None):
                error = self.result("wait-guest", *args, status=1)["error"]
                self.assertIn(message, error)
                self.assertIn("safe to wait again", error)

    def test_only_a_wait_retries_the_first_status_and_only_while_the_app_is_busy(self):
        for command, reason, retried in ((("wait-guest",), "ownerUnavailable", False), (("key", "enter"), "timedOut", False),
                                         (("wait-guest",), "timedOut", True)):
            with self.subTest(command=command, reason=reason), self.native_status(reason):
                self.assertIn("BridgeVM status failed", self.result(*command, status=1)["error"])
                self.assertEqual(self.statuses > 1, retried)
        self.assertEqual(self.ctl.read_text(), "")

    def test_busy_status_before_dispatch_rechecks_the_same_run_and_sends_once(self):
        self.answer = lambda command: (0, "once")
        with self.native_status(self.session, "timedOut", self.session):
            self.assertEqual(self.result("exec", stdin=b"1")["output"], "once")
            self.assertEqual(self.statuses, 3)
        self.assertEqual(len(self.ctl.read_text().splitlines()), 1)

        other = dict(self.session, ownedProcess=dict(token="new", processID=os.getpid()))
        with self.native_status(self.session, "transportFailure", other):
            self.assertIn(vmctl.RUN_CHANGED, self.result("exec", status=1, stdin=b"1")["error"])
        self.assertEqual(len(self.ctl.read_text().splitlines()), 1)

    def test_a_later_running_report_is_not_the_reason_why_the_first_query_failed(self):
        failed = SimpleNamespace(returncode=1, stdout='{"unavailableReason":"ownerUnavailable"}', stderr="")
        running = SimpleNamespace(returncode=0, stdout="VM status: work\nState: Running\n", stderr="")
        options = vmctl.parser().parse_args(["exec", "work"])
        with patch.object(vmctl.subprocess, "run", side_effect=[failed, running]):
            with self.assertRaisesRegex(vmctl.ControlError, "status failed"):
                QUERY(options, "status", 5)

    def test_a_pending_start_does_not_suggest_starting_the_vm_again(self):
        self.session = dict(ownership="not-observed", configurationMatch="same", pendingStart=True)
        for args in [("wait-guest",), ("key", "enter")]:
            self.assertIn("preparing to start", self.result(*args, status=1)["error"])
        self.assertEqual(self.ctl.read_text(), "")

    def test_shutdown_without_a_guest_service_does_not_claim_the_vm_stopped(self):
        self.session.update(connectionState="stopping", guestServiceStarted=False)
        for args in [("wait-guest",), ("key", "enter")]:
            self.assertIn("shutting down", self.result(*args, status=1)["error"])
        self.assertEqual(self.ctl.read_text(), "")

    def test_a_vm_whose_shutdown_an_app_blocks_still_takes_commands(self):
        self.session.update(connectionState="stopping")
        self.assertIn("service started", self.result("wait-guest")["output"])
        self.answer = lambda command: (0, "closed")
        self.assertEqual(self.result("exec", stdin=b"1")["output"], "closed")

    def test_an_older_app_cannot_confirm_service_start_but_still_takes_commands(self):
        del self.session["guestServiceStarted"]
        self.assertIn("Update BridgeVM", self.result("wait-guest", status=1)["error"])
        self.answer = lambda command: (0, "done")
        self.assertEqual(self.result("exec", stdin=b"1")["output"], "done")

    def test_nothing_is_queued_for_a_paused_starting_replaced_or_custom_run(self):
        changes = [dict(paused=True), dict(guestServiceStarted=False), dict(connectionState="booting"), dict(driveDisconnected=True),
                   dict(ownedProcess=dict(token="other", processID=os.getpid())), dict(standardAutomationPaths=False)]
        for change in changes:
            for args, channel in ((("key", "enter"), self.ctl), (("resize", "800x600"), self.vmm)):
                original, self.statuses = self.session, 0
                self.on_status = lambda count: count == 2 and setattr(self, "session", dict(original, **change))
                with self.subTest(change=change, args=args):
                    self.assertTrue(self.result(*args, status=1)["error"])
                    self.assertEqual(channel.read_text(), "")
                self.session = original
        self.session["paused"] = True  # A capture can still use the last frame.
        self.on_status = lambda count: None
        self.result("screenshot", self.root / "paused.png")
        error = self.result("screenshot", self.root / "x.png", "--window", "7:9", status=1)["error"]
        self.assertIn("paused", error)
        self.assertIn("already requested Resume", error)

    def test_resize_cannot_append_during_a_locked_app_write(self):
        with self.vmm.open("r+b") as app:
            fcntl.flock(app, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertIn("busy", self.result("resize", "1600x900", status=1)["error"])
        self.assertEqual(self.vmm.read_text(), "")

    def test_control_and_log_files_are_never_symlinks(self):
        self.ctl.rename(self.root / "real")
        self.ctl.symlink_to(self.root / "real")
        self.assertNotIn(str(self.root), self.result("key", "enter", status=1)["error"])
        self.assertEqual((self.root / "real").read_text(), "")


class ReplyTests(Run):
    def test_exec_preserves_guest_output_exit_status_and_source_line_endings(self):
        source = 'using namespace System.Text\r\n"한\r\nb".Length\r\n'
        path = self.root / "query.ps1"
        path.write_bytes(source.encode("utf-8-sig"))
        for code, status in [(0, 0), (17, 17), (-1, 1)]:
            self.answer = lambda command: (code, '한🙂\r\n{"ok":true}\n')
            for given in (("--file", path), ()):
                self.assertEqual(self.result("exec", *given, status=status, stdin=b"" if given else path.read_bytes()),
                                 {"output": '한🙂\r\n{"ok":true}\n'})
        payloads = [base64.b64decode(c.rsplit(" ", 1)[1]).decode("utf-16-le").split("\n", 1) for c in self.sent]
        self.assertEqual([body for _, body in payloads], [source] * 6)
        self.assertEqual(len({comment for comment, _ in payloads}), 6)
        self.assertIn("cmd.exe limit", self.result("exec", status=1, stdin=b"x" * 5000)["error"])
        self.assertEqual(len(self.ctl.read_text().splitlines()), 6)

    def test_linux_exec_from_standard_input_drops_carriage_returns(self):
        def answer(command):
            _, _, request, _, script = command.split()
            scripts.append(base64.b64decode(script).decode())
            self.write(f"BVAGENT CMD BVQGA {request} exit=0\nBVAGENT END BVQGA {request}\n")

        scripts, self.answer = [], answer
        source = b"if true; then\r\n  echo ok\r\nfi\r\n"
        path = self.root / "script.sh"
        path.write_bytes(source)
        record = dict(backendKind="hvf-engine", guestOS="linux", bundlePath=str(self.root))
        with patch.object(vmctl, "saved_record", return_value=record):
            self.result("exec", stdin=source)
            self.result("exec", "--file", path)  # A file stays as it is.
        self.assertEqual(scripts, ["if true; then\n  echo ok\nfi\n", source.decode()])

    def test_exec_keeps_windows_codes_that_do_not_fit_the_shell_status(self):
        for code in (3010, -1073741819):
            with self.subTest(code=code):
                self.answer = lambda command: (code, "done")
                result = self.result("exec", stdin=f"exit {code}".encode(), status=1)
                self.assertEqual(result, {"output": "done", "guestExitCode": code})

    def test_exec_drops_powershell_progress_and_keeps_its_errors(self):
        # As a VM answered (2026-12-25), and an error record.
        objs = '<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04">{}</Objs>'
        progress = '<Obj S="progress" RefId="0"><TN RefId="0"><T>System.Object</T></TN><MS><PR N="Record"><AV>Preparing modules</AV></PR></MS></Obj>'
        error = progress + '<S S="Error">Get-Item : 없는 &lt;x&gt;_x000D__x000A_</S><S S="Error">at line 1_x000D__x000A_</S>'
        plain = "Export-Clixml writes " + objs.format("<S>kept</S>")
        for printed, output in ((f"#< CLIXML\r\nOK\r\n{objs.format(progress)}", "OK\r\n"),
                                (f"#< CLIXML\r\nOK\r\n{objs.format(error)}", "OK\r\nGet-Item : 없는 <x>\r\nat line 1\r\n"), (plain, plain)):
            self.answer = lambda command: (0, printed)
            self.assertEqual(self.result("exec", stdin=b"1")["output"], output)

    def test_only_a_new_matching_reply_counts_and_guest_text_cannot_end_it(self):
        request = "12345678-1234-1234-1234-123456789abc"
        label = "POINTERINPUT " + request
        self.write(f"BVAGENT CMD {label} exit=9\n| stale\nBVAGENT END {label}\n")

        def answer(command):
            # An older probe prints guest lines without the `| `.
            self.write(f"BVAGENT CMD POINTERINPUT other exit=0\nBVAGENT END POINTERINPUT other\nBVAGENT CMD {label} exit=7\r\n"
                       f"| BVAGENT END {label}\n| BVAGENT READY not a restart\nbare\nBVAGENT END {label}\r\n")

        self.answer = answer
        with patch.object(vmctl.uuid, "uuid4", return_value=request):
            self.assertEqual(self.result("pointer", "move:1x1", status=7)["output"],
                             f"BVAGENT END {label}\nBVAGENT READY not a restart\nbare")
        self.assertEqual(self.ctl.read_text(), f"{label} bW92ZToxeDE=\n")

    def test_a_large_reply_inside_the_deadline_is_not_reported_as_timed_out(self):
        self.answer = lambda command: (0, "\n".join(["x" * 1022] * 4096))
        self.assertEqual(self.result("exec", stdin=b"1")["output"].count("x" * 1022), 4096)

    def test_a_timeout_or_restart_is_uncertain_and_never_resent(self):
        for text, message in (("", "may still run"), ("BVAGENT re-READY guest\r\n", "restarted.*may have run"),
                              ("PSCI SYSTEM_RESET: reboot 1/2\n", "restarted.*may have run")):
            self.ctl.write_text("")
            self.sent.clear()
            self.answer = lambda command: self.write(text)
            with self.subTest(text=text):
                self.assertRegex(self.result("exec", status=1, stdin=b"1")["error"], message)
                self.assertEqual(len(self.ctl.read_text().splitlines()), 1)

    def test_linux_resize_needs_published_pixels_even_when_the_size_matches(self):
        def publish(sequence):
            header = struct.pack("<6IQ32x", 0x42564642, 1, 800, 600, 3200, 0x34325258, sequence)
            self.display.write_bytes(header + bytes(3200 * 600))

        self.answer = lambda command: self.write("live input accepted: resize=800x600\n")
        record = dict(backendKind="hvf-engine", guestOS="linux", bundlePath=str(self.root))
        publish(0)
        with patch.object(vmctl, "saved_record", return_value=record):
            missing = self.result("resize", "800x600", status=1)
            self.assertIn("screenshot", missing["error"])
            self.assertNotIn("lastPublishedSize", missing)
            # The next request gets a picture after its receipt, not when the header arrives.
            def deliver(delay):
                if len(self.sent) == 2:
                    publish(2)
                self.sleep(delay)

            with patch.object(vmctl.time, "sleep", side_effect=deliver):
                self.assertIn("800x600", self.result("resize", "800x600")["output"])
            self.assertEqual(self.sent, ["RESIZE 800x600"] * 2)

    def test_linux_resize_reports_the_last_published_size_not_a_new_runs_picture(self):
        header = struct.pack("<6IQ32x", 0x42564642, 1, 800, 600, 3200, 0x34325258, 2)
        self.display.write_bytes(header + bytes(3200 * 600))
        self.answer = lambda command: self.write("live input accepted: resize=" + command.split()[1] + "\n")
        record = dict(backendKind="hvf-engine", guestOS="linux", bundlePath=str(self.root))
        with patch.object(vmctl, "saved_record", return_value=record):
            mismatch = self.result("resize", "1280x800", status=1)
            with self.subTest("unconfirmed size"):
                self.assertIn("800x600", mismatch["error"])
                self.assertIn("1280x800", mismatch["error"])
                self.assertEqual(mismatch["lastPublishedSize"], "800x600")

            def replace_after_dispatch(command):
                self.session["ownedProcess"]["token"] = "replacement"
                self.write("live input accepted: resize=800x600\n")

            self.answer = replace_after_dispatch
            changed = self.result("resize", "800x600", status=1)
            self.assertEqual(changed["error"], vmctl.RUN_CHANGED)
            self.assertNotIn("lastPublishedSize", changed)
            self.assertEqual(self.sent, ["RESIZE 1280x800", "RESIZE 800x600"])

    def test_resize_requires_the_requested_size_to_be_read_back(self):
        for after, status in (("1280x800", 1), ("2560x1600", 0)):
            reply = f"BVDISPLAY target=2560x1600 virtio=found before=1280x800 after={after} primary=DISPLAY1 result=0\r\n"
            self.answer = lambda command: (0, reply)
            result = self.result("resize", "2560x1600", status=status)
            self.assertEqual((result["output"], "error" in result), (reply, bool(status)))
        self.assertEqual((self.vmm.read_text(), self.ctl.read_text()), ("RESIZE 2560x1600\n" * 2, ""))
        # The host's own refusal, not a guest line that looks like it, ends the wait for Windows.
        refusal = "live input rejected: kind=resize 1440x900 (no-gpu/out-of-range)"
        self.answer = lambda command: self.write(f"| {refusal}\n{refusal}\r\n")
        self.assertIn("display driver", self.result("resize", "1440x900", status=1)["error"])


class AppTests(Run):
    ID = r"{6D809377-6AF0-444B-8957-A3773F02200E}\한글\Notepad++.exe"

    def row(self, name, app_id=ID):
        return f"{b64(name)}|{b64(app_id)}"

    def test_apps_decodes_rows_and_skips_what_could_harm_a_terminal(self):
        rows = [self.row("  한\x1b글\u202e🙂  "), "%%%|QUJD", "/w==|QUJD", "one", self.row("Bad ID", "a\x1b[2J")]
        self.answer = lambda command: (0, "\r\n".join(rows))
        self.assertEqual(self.result("apps")["apps"], [{"id": self.ID, "name": "한글🙂"}])
        self.answer = lambda command: (255, "unknown token: private")
        self.assertEqual(self.result("apps", status=255), {"error": vmctl.UNSUPPORTED_APPS})

    def test_launch_requires_an_exact_listed_id_and_an_explicit_receipt(self):
        for supplied, reply, status, requested in [
                ("Paint", None, 1, False), (self.ID.lower(), None, 1, False), ("notepad", (0, "BVSTARTAPP ok"), 0, True), (self.ID, (0, "BVSTARTAPP ok\r\n"), 0, True),
                (self.ID, (255, "private"), 255, False), (self.ID, (1, "BVSTARTAPP refused"), 1, False),
                (self.ID, (9, "BVSTARTAPP ok"), 9, None), (self.ID, (0, "private"), 1, None), (self.ID, (), 1, None)]:
            self.ctl.write_text("")
            self.sent.clear()
            self.answer = lambda command: (0, self.row("Notepad")) if command.startswith("STARTAPPS ") else reply
            with self.subTest(supplied=supplied, reply=reply):
                result = self.result("launch-app", supplied, status=status)
                self.assertIs(result["requested"], requested)
                self.assertNotIn("private", str(result))
                self.assertEqual(self.verbs(), ["STARTAPPS"] + ["STARTAPP"] * (reply is not None))
                if requested is None:
                    self.assertIn("Check Windows before retrying", result["error"])

    def test_restart_between_list_and_launch_stops_before_the_mutation(self):
        def answer(command):
            self.write(f"BVAGENT CMD {command} exit=0\n| {self.row('Editor')}\nBVAGENT END {command}\nBVAGENT re-")

        self.answer = answer
        self.on_status = lambda count: count == 3 and self.write("READY guest\r\n")  # A split record.
        result = self.result("launch-app", self.ID, status=1)
        self.assertIs(result["requested"], False)
        self.assertIn("restarted", result["error"])
        self.assertEqual(self.verbs(), ["STARTAPPS"])


class QueryTests(Run):
    def test_controls_name_an_old_relay_or_agent(self):
        for reply in (lambda c: self.write(f"BVAGENT {c} -> PONG\n"), lambda c: (255, "unknown token: CONTROLS")):
            self.answer = self.with_windows(reply)
            self.assertIn("Update BridgeVM and Guest Tools", self.result("windows", "7:9", status=1)["error"])
            self.assertIs(self.result("press-control", "--no-state", "7:9", "button", "OK", status=1)["requested"], False)
        self.answer = self.with_windows(lambda command: (1, "private"))
        self.assertNotIn("private", self.result("windows", "7:9", status=1)["error"])
        self.assertIn("HWND:PID", self.result("windows", "7:9\nPING", status=1)["error"])


class Relay:
    def __init__(self, *replies):
        self.replies = list(replies)

    def send(self, command):
        self.command = command.encode()

    def next_line(self):
        return self.replies.pop(0).replace(b"@", b"BVAGENT " + self.command)


class WindowInventory(unittest.TestCase):
    def test_complete_list_in_guest_order_with_optional_tokens(self):
        title = "\ufeff 한글 — 📝\nWINEND "
        rows = vmctl.windows(Relay(b"BVAGENT WINLIST other WINEND", b"BVAGENT WINCHANGED",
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
            guest = Relay(b"@ WIN 4 1 0 0 1 1 QQ==", bad.replace(b"CMD WINLIST", b"CMD #"))
            read = guest.next_line
            guest.next_line = lambda: read().replace(b"#", guest.command)
            with self.assertRaises(vmctl.ControlError):
                vmctl.windows(guest)


class WindowWaitTests(Run):
    def test_waiting_for_a_title_or_a_close_only_repeats_the_list(self):
        editor, dialog = f"WIN 7 9 0 0 4 4 {b64('Notes - Editor')} fg=1", f"WIN 8 9 0 0 2 2 {b64('Save As')} fg=1"
        shown = [[editor], [editor, dialog], [editor]]

        def answer(command):
            if command.startswith("PING "):
                return 0, "END complete"
            rows = shown.pop(0) if len(shown) > 1 else shown[0]
            self.write("".join(f"BVAGENT {command} {row}\n" for row in [*rows, "WINEND"]))

        self.answer = answer
        self.assertEqual(len(self.result("windows", "--wait-title", "save as")["windows"]), 2)
        self.assertEqual(len(self.result("windows", "--wait-closed", "8:9")["windows"]), 1)
        self.assertEqual(set(self.verbs()), {"WINLIST", "PING"})
        # Windows opened it behind the others.
        shown[:] = [[dialog, editor.replace(" fg=1", "")]]
        self.assertEqual(self.result("windows", "--wait-title", "notes")["controlsWindow"], "7:9")
        # An invisible helper of the app is in front, without controls of its own.
        shown[:] = [[dialog + " pop=1", editor.replace(" fg=1", "")]]
        self.assertEqual(self.result("windows")["controlsWindow"], "7:9")
        shown[:] = [[editor]]
        late = self.result("windows", "--wait-title", "Open", status=1)
        self.assertEqual([w["title"] for w in late["windows"]], ["Notes - Editor"])
        self.assertIn("still open", self.result("windows", "--wait-closed", "7:9", status=1)["error"])


class FileTests(Run):
    def setUp(self):
        super().setUp()
        self.staged = []
        self.source = self.root / "보고서.txt"
        self.source.write_bytes(b"private bytes")

    def put(self, state):
        """The relay: file_drop.rs reads a staging folder and logs only its ID."""
        def answer(command):
            verb, request, folder, flag = command.split()
            self.assertEqual((verb, flag), ("BVDROP", "name"))
            folder = Path(base64.b64decode(folder).decode())
            self.staged.append(folder)
            self.received = {item.name: item.read_bytes() for item in folder.iterdir()}
            self.write(f"BVAGENT DROP done other files=1 bytes=9\nBVAGENT DROP start {request} files=1 bytes=13 t=1\n")
            self.write(state.format(request))
        return answer

    def test_put_reports_the_name_windows_used_and_removes_its_copy(self):
        name = b64("보고서 (2).txt")
        self.answer = self.put(f"BVAGENT DROP done {{}} files=1 bytes=13 ms=2 name={name} t=2\n")
        named = self.result("put-file", self.source)
        self.assertEqual(named["file"], dict(folder="Desktop", name="보고서 (2).txt", bytes=13))
        self.assertEqual(named["output"], "Copied to the Windows desktop as '보고서 (2).txt'.")
        self.assertEqual(self.received, {"보고서.txt": b"private bytes"})
        self.answer = self.put("BVAGENT DROP done {} files=1 bytes=13 ms=2 t=2\n")  # A relay without the name field.
        before = len(self.sent)
        unnamed = self.result("put-file", self.source, "--name", "b.txt")
        self.assertEqual(len(self.sent), before + 1)
        self.assertEqual(unnamed["file"], dict(folder="Desktop", name=None, bytes=13))
        self.assertIn("Check the desktop for a renamed copy", unnamed["output"])
        self.assertEqual(list(self.received), ["b.txt"])
        for state, message in (("BVAGENT DROP failed {} guest-error bad-name files=0/1\n", "file name"),
                               ("BVAGENT DROP failed {} agent-too-old files=0/1\n", "Update Guest Tools"),
                               ("BVAGENT DROP failed {} staging-unreadable\n", "Mac"),
                               ("BVAGENT DROP failed {} stalled files=0/1 bytes=13/13 t=2\n", "may still arrive"),
                               ("BVAGENT DROP failed {} agent-restarted files=0/1 bytes=13/13 t=2\n", "may still arrive"),
                               ("", "may still arrive")):
            self.answer = self.put(state)
            self.assertIn(message, self.result("put-file", self.source, status=1)["error"])
        self.assertFalse([folder for folder in self.staged if folder.exists()])
        sent = len(self.sent)
        for bad in ("a/b", "a\\b", ".."):
            self.assertIn("without a folder", self.result("put-file", self.source, "--name", bad, status=1)["error"])
        self.assertEqual(len(self.sent), sent)

    def test_relay_does_not_need_access_to_the_callers_temp_folder(self):
        # The app may have no access to the terminal's external drive.
        with patch.object(tempfile, "tempdir", str(self.root)):
            self.answer = self.put("BVAGENT DROP done {} files=1 bytes=13\n")
            self.result("put-file", self.source)
            self.answer = self.get("BVAGENT DRAGOUT done {} files=1 bytes=6\n")
            self.result("get-file", r"C:\out\결과 1.txt", self.root / "received")
        for folder in self.staged:
            self.assertFalse(folder.is_relative_to(self.root.resolve()))
            self.assertFalse(folder.exists())

    def get(self, state, name="결과 1.txt"):
        """The relay: file_out.rs makes the folder, its items list and the file."""
        def answer(command):
            verb, request, folder, *path = command.split()
            if request == "cancel":
                return
            folder = Path(base64.b64decode(folder).decode())
            self.staged.append(folder)
            self.assertEqual(base64.b64decode(path[0]).decode(), "C:\\out\\" + name)
            (folder / "0").mkdir(parents=True)
            staged = folder / "0" / name
            staged.write_bytes(b"result")
            self.download_inode = staged.stat().st_ino
            if sys.platform == "darwin":
                vmctl.subprocess.run(["/usr/bin/xattr", "-w", "com.apple.quarantine", "0081;0;BridgeVM;", staged], check=True)
            (folder / "items").write_text(f"f 0/{name}\n")
            self.write(f"BVAGENT DRAGOUT offered {request} items=1 files=1 bytes=6\n" + state.format(request))
        return answer

    def test_get_preserves_unicode_separators_in_windows_file_names(self):
        name = "결과\u2028Sales\u2029Report.txt"
        self.answer = self.get("BVAGENT DRAGOUT done {} files=1 bytes=6 t=3\n", name)
        output = self.root / "report.txt"
        self.assertEqual(self.result("get-file", "C:\\out\\" + name, output)["file"]["bytes"], 6)
        self.assertEqual(output.read_bytes(), b"result")
        self.assert_quarantined(output)

    def test_get_saves_a_new_quarantined_file_and_cancels_what_it_gives_up_on(self):
        local = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(local.cleanup)
        get = "get-file", r"C:\out\결과 1.txt", Path(local.name) / "result.txt"
        for state, message in (("BVAGENT DRAGOUT none {}\n", "full path"), ("BVAGENT DRAGOUT failed {} changed\n", "finished writing"),
                               ("BVAGENT DRAGOUT failed {} agent-restarted\n", "Guest Tools restarted"),
                               ("", "Timed out")):
            self.answer = self.get(state)
            self.assertIn(message, self.result(*get, status=1)["error"])
            self.assertFalse(get[2].exists())
        request = self.ctl.read_text().splitlines()[-2].split()[1]
        self.assertEqual(self.ctl.read_text().splitlines()[-1], f"BVDRAGOUT cancel {request}")
        self.sent.append("cancel")
        self.answer = self.get("BVAGENT DRAGOUT done {} files=1 bytes=6 t=3\n")
        self.assertEqual(self.result(*get)["file"], dict(name="result.txt", bytes=6))
        self.assertEqual(get[2].read_bytes(), b"result")
        self.assertEqual(get[2].stat().st_ino, self.download_inode)  # No second copy on the same volume.
        self.assert_quarantined(get[2])
        sent = len(self.ctl.read_text())
        self.assertIn("already exists", self.result(*get, status=1)["error"])
        self.assertIn("file or folder", self.result(*get[:2], self.root, status=1)["error"])
        self.assertEqual(len(self.ctl.read_text()), sent)
        self.assertFalse([folder for folder in self.staged if folder.exists()])

    def assert_quarantined(self, path):
        if sys.platform == "darwin":
            mark = vmctl.subprocess.run(["/usr/bin/xattr", "-p", "com.apple.quarantine", path], capture_output=True, text=True)
            self.assertTrue(mark.stdout.startswith("0081;"))

    @unittest.skipUnless(sys.platform == "darwin", "macOS fcopyfile and quarantine metadata")
    def test_get_to_a_drive_without_exclusive_rename_preserves_quarantine_and_a_competing_save(self):
        self.answer = self.get("BVAGENT DRAGOUT done {} files=1 bytes=6 t=3\n")
        output = self.root / "download"
        for conflict in (False, True):
            def unsupported(source, dest):
                if source.is_relative_to(self.staged[-1]):
                    raise OSError(errno.EXDEV, "Cross-device link")
                if conflict:
                    output.write_bytes(b"other save")
                raise OSError(errno.ENOTSUP, "Operation not supported")

            with patch.object(vmctl, "publish_download", unsupported):
                result = self.result("get-file", r"C:\out\결과 1.txt", output, status=int(conflict))
            if conflict:
                self.assertIn("already exists", result["error"])
                self.assertEqual(output.read_bytes(), b"other save")
            else:
                self.assertEqual(output.read_bytes(), b"result")
                self.assert_quarantined(output)
            output.unlink()

    @unittest.skipUnless(sys.platform == "darwin", "macOS fcopyfile")
    def test_get_without_exclusive_rename_keeps_a_save_that_replaces_the_open_target(self):
        source = self.root / "staged"
        source.write_bytes(b"guest")
        output = self.root / "download"

        def replacing_copy(src, dst, state, flags):
            save = self.root / "editor-save"
            save.write_bytes(b"my work")
            save.replace(output)
            os.write(dst, os.read(src, 5))
            if failed:
                raise OSError(errno.ENOSPC, "Full drive")
            return 0

        for failed in (False, True):
            with patch("ctypes.CDLL") as library:
                library.return_value.fcopyfile.side_effect = replacing_copy
                with self.assertRaises(FileExistsError if not failed else OSError):
                    vmctl.copy_to_new_file(source, output)
            self.assertEqual(output.read_bytes(), b"my work")
            output.unlink()

    def test_get_across_volumes_publishes_only_the_completed_copy_and_never_removes_another_save(self):
        self.answer = self.get("BVAGENT DRAGOUT done {} files=1 bytes=6 t=3\n")
        publish, run = vmctl.publish_download, vmctl.subprocess.run

        def across_volumes(source, output):
            if source.is_relative_to(self.staged[-1]):
                raise OSError(errno.EXDEV, "Cross-device link")
            return publish(source, output)

        def slow_copy(args, **kwargs):
            if args[0] != "/bin/cp":
                return run(args, **kwargs)
            self.assertFalse(output.exists())
            if outcome != "success":
                save = folder / "editor-save"
                save.write_bytes(b"my work")
                save.replace(output)
            if outcome == "copy error":
                args[-1].write_bytes(b"partial")
                raise vmctl.subprocess.CalledProcessError(1, args)
            return run(args, **kwargs)

        for outcome in ("competing save", "copy error", "success"):
            with self.subTest(outcome=outcome), patch.object(vmctl, "publish_download", across_volumes), \
                    patch.object(vmctl.subprocess, "run", slow_copy):
                folder = self.root / outcome
                folder.mkdir()
                output = folder / "result.txt"
                result = self.result("get-file", r"C:\out\결과 1.txt", output, status=int(outcome != "success"))
                self.assertEqual(list(folder.iterdir()), [output])
                self.assertFalse(self.staged[-1].exists())
                if outcome == "success":
                    self.assertEqual(result["file"], dict(name="result.txt", bytes=6))
                    self.assertEqual(output.read_bytes(), b"result")
                    self.assert_quarantined(output)
                else:
                    self.assertIn("already exists" if outcome == "competing save" else "Could not save", result["error"])
                    self.assertEqual(output.read_bytes(), b"my work")


class ControlTests(Run):
    ROW = f"button 1 1 2 30 40 {b64('OK')} - -"

    def test_a_list_cut_short_keeps_its_controls_and_says_so(self):
        for ending, complete in (("\nEND complete", True), ("\nEND partial", False), ("", False)):
            self.answer = self.with_windows(lambda command: (0, self.ROW + ending))
            result = self.result("windows", "7:9")
            self.assertEqual(([c["name"] for c in result["controls"]], result["complete"]), (["OK"], complete))
        self.answer = self.with_windows(lambda command: (0, "END complete"))  # An installer run as administrator.
        for args in ((), ("7:9",)):
            self.assertIn("administrator", self.result("windows", *args)["stateError"])
        self.answer = self.with_windows(lambda command: (0, "END partial"))
        for args in ((), ("7:9",)):
            self.assertIn("too slow", self.result("windows", *args)["stateError"])
        for reply, message in (((0, "ERR timeout"), "too slow"), ((0, self.ROW + " private\nEND complete"), "Invalid control list"),
                               ((0, "ERR start 5"), "could not read")):
            self.answer = self.with_windows(lambda command: reply)
            result = self.result("windows", "7:9", status=1)
            self.assertIn(message, result["error"])
            self.assertNotIn("controls", result)

    def test_after_a_posted_click_read_the_result_without_clicking_again(self):
        for reply in ("END complete", "END partial", "ERR timeout"):
            with self.subTest(reply=reply):
                self.answer = self.with_windows(lambda cmd: (0, reply if " list " in cmd else "SENT click\nPOSTED"))
                before = len(self.sent)
                result = self.result("press-control", "7:9", "button", "OK")
                self.assertTrue(result["requested"])
                self.assertFalse(result["confirmed"])
                self.assertIn("Check the result", result["stateError"])
                self.assertEqual(sum(" press " in cmd for cmd in self.sent[before:]), 1)

    def test_service_loss_reading_the_result_does_not_suggest_another_press(self):
        def pressed(command):
            self.session["guestServiceStarted"] = False
            return 0, "SENT invoke\nDONE"

        self.answer = pressed
        result = self.result("press-control", "7:9", "button", "OK")
        self.assertTrue(result["requested"] and result["confirmed"])
        self.assertIn("Check the result", result["stateError"])
        self.assertNotIn("again", result["stateError"])
        self.assertEqual(len(self.sent), 1)

    def test_a_posted_click_is_requested_but_not_confirmed(self):
        for ending, confirmed in (("DONE", True), ("POSTED", False)):
            self.answer = lambda command: (0, "SENT click\n" + ending)
            result = self.result("press-control", "--no-state", "7:9", "button", "OK")
            self.assertEqual((result["requested"], result["confirmed"]), (True, confirmed))
            self.assertEqual("check the result" in result["output"], not confirmed)

    def test_a_press_is_repeated_never_and_uncertain_once_it_may_have_been_sent(self):
        for reply, requested, message in [((0, "SENT invoke\nDONE"), True, None), ((0, "SENT invoke"), None, "may have opened a dialog"),
                                          ((0, "ERR ambiguous"), False, "Add its id"), ((0, "ERR timeout"), False, "too slow"),
                                          ((1, "ERR unavailable"), False, "could not read"), ((0, ""), None, "not repeated"),
                                          ((0, "<base64 decode error: private>"), None, "not repeated"), ((), None, "not repeated")]:
            before = len(self.sent)
            self.answer = lambda command: reply
            with self.subTest(reply=reply):
                result = self.result("press-control", "--no-state", "7:9", "button", "OK", status=int(message is not None))
                self.assertIs(result["requested"], requested)
                self.assertIn(message or "", result.get("error", ""))
                self.assertNotIn("private", str(result))
                self.assertEqual(len(self.sent), before + 1)
        sent = len(self.sent)
        for args in (("7:9", "button", ""), ("7:9", "button x", "OK"), ("7:9\nPING", "button", "OK")):
            self.assertIs(self.result("press-control", "--no-state", *args, status=1)["requested"], False)
        self.assertEqual(len(self.sent), sent)


class InputTests(Run):
    def receipt(self, count):
        return lambda command: (0, f"BVINPUT_INSERTED {command.split()[1]} {count}")

    def payload(self):
        return base64.b64decode(self.ctl.read_text().splitlines()[-1].split()[2]).decode()

    def test_key_and_pointer_need_an_insertion_receipt_and_are_sent_once(self):
        for args in (("key", "ctrl+v"), ("pointer", "scrollunits:1,2@3x4:cs")):
            self.answer = self.receipt(4)
            self.assertIn("BVINPUT_INSERTED", self.result(*args)["output"])
            self.assertEqual(self.payload(), args[1])
            for output in ("", "<base64 decode error: invalid output>", "BVINPUT_INSERTED other 4"):
                self.answer = lambda command: (0, output)
                self.assertIn("not replayed", self.result(*args, status=1)["error"])
        self.assertEqual(len(self.sent), 8)
        # An unsupported key is the guest's to refuse. It is not typed as text instead.
        self.answer = lambda command: (1, "BVINPUT_FAILED req unsupported-key-input")
        self.assertIn("Nothing was sent", self.result("key", "7", status=1)["error"])
        self.assertEqual(set(self.verbs()), {"KEYINPUT", "POINTERINPUT"})
        # What Windows answers at an administrator prompt.
        self.answer = lambda command: (1, "BVINPUT_FAILED req Exception: unicode-input-incomplete inserted=0 requested=2")
        for args in (("key", "enter"), ("pointer", "drag:0x0,1x0", "--on", self.capture()), ("text", "a")):
            error = self.result(*args, status=1)["error"]
            self.assertNotIn("may still", error)
            self.assertIn("Nothing was sent", error)
            self.assertIn("administrator prompt", error)

    def test_a_click_lands_on_the_pixel_of_its_image(self):
        for action, crop, x, y in [("move", "full", 0, 0), ("click", "full", 37, 51), ("doubleclick", "full", 1279, 799),
                                   ("click", "100,50,320,80", 7, 9)]:
            self.answer = self.receipt(4)
            ref = f"{self.capture().partition('/')[0]}/1280x800/{crop}/-/0"
            result = self.result("pointer", f"{action}:{x}x{y}", "--on", ref)
            self.assertEqual(result.get("insertedEvents"), 4 if action == "doubleclick" else None)
            geometry, point = self.payload().split("/")
            self.assertEqual(geometry, action + ":1280x800")
            # Guest Tools expands to SendInput units. Check where Windows lands, not the inverse formula.
            dx, dy = [(int(n) * 65535 + 16383) // 32767 for n in point.split("x")]
            left, top = (100, 50) if crop != "full" else (0, 0)
            self.assertEqual((dx * 1280 // 65536, dy * 800 // 65536), (x + left, y + top))
        sent, ref = self.ctl.read_text(), self.capture()
        for value in ("click:2x0", "move:0x1", "scroll:0x0", "click:2/0x0", "click:0x0,1x0", "drag:0x0", "click:1@0x0"):
            self.assertTrue(self.result("pointer", value, "--on", ref, status=1)["error"])
        self.assertEqual(self.ctl.read_text(), sent)

    def capture(self):
        path = self.root / f"{self.now}-{len(list(self.root.glob('*.png')))}.png"
        return self.result("screenshot", path)["metadata"]["ref"]

    def test_bad_image_references_never_fall_back_to_raw_coordinates(self):
        ref = self.capture()
        self.answer = self.receipt(2)
        for bad in ("", ref.replace("/full/", "/0,0,3,1/"), ref.replace("/2x1/full/", "/0x1/0,0,1,1/"),
                    ref.replace("/full/-/", "/full/7:9/"), ref.replace("/full/", "/0,0,1/")):
            with self.subTest(ref=bad):
                message = self.result("pointer", "click:0x0", "--on", bad, status=1)["error"]
                self.assertIn("ref", message)
        self.assertEqual(self.ctl.read_bytes(), b"")
        self.assertEqual(self.vmm.read_bytes(), b"")

    def test_a_click_is_bound_to_the_run_and_guest_session_of_its_screenshot(self):
        self.write("BVAGENT re-")
        ref = self.capture()
        self.answer = self.receipt(2)
        click = "pointer", "click:0x0", "--on"
        self.write("not yet\nbusy\n")
        self.result(*click, ref)
        self.write("BVAGENT re-")
        ref = self.capture()
        self.write("READY guest\n")
        self.assertIn("restarted", self.result(*click, ref, status=1)["error"])
        ref = self.capture()
        self.session["ownedProcess"]["token"] = "other"
        for bad in (ref, "0" + ref, "bad"):
            self.assertIn("this VM" if bad == "bad" else "started again", self.result(*click, bad, status=1)["error"])
        self.assertEqual(len(self.sent), 1)

    def test_move_on_a_mismatched_display_asks_for_a_current_screenshot(self):
        self.answer = lambda _: (1, 'BVINPUT_FAILED req Exception calling "BuildPointer" with "1" argument(s): "pointer-input-display"')
        result = self.result("pointer", "move:1x0", "--on", self.capture(), status=1)
        self.assertIn("Nothing was sent", result["error"])
        self.assertIn("one active display", result["error"])
        self.assertIn("new screenshot at the current size", result["error"])
        self.assertEqual(self.verbs(), ["POINTERINPUT"])

    def test_short_pointer_receipts_do_not_confirm_a_double_click_or_drag(self):
        ref = self.capture()
        for gesture, count in (("doubleclick:0x0", 2), ("drag:0x0,1x0", 13)):
            self.answer = self.receipt(count)
            with self.subTest(gesture=gesture):
                reply = self.result("pointer", gesture, "--on", ref, status=1)
                self.assertIn("not replayed", reply["error"])
                self.assertNotIn("insertedEvents", reply)
        self.assertEqual(self.verbs(), ["POINTERINPUT", "POINTERINPUT"])

    def test_drag_reports_what_may_have_happened_and_is_never_repeated(self):
        ref = self.capture().replace("/full/-/", "/0,0,2,1/7:9/")  # As --window gives it.
        drag = "pointer", "drag:0x0,1x0", "--on", ref
        self.answer = self.receipt(14)
        self.assertEqual(self.result(*drag)["insertedEvents"], 14)
        self.assertEqual(self.payload(), "drag:2x1/8192x16384,24576x16384@7:9:0,0,2,1")
        # PowerShell wraps a module's reason, in the language of Windows (test-bvagent-pointer-drag.ps1).
        failed = 'BVINPUT_FAILED req Exception calling "InsertPointer" with "1" argument(s): "{}"'
        for reply, message in [((1, failed.format("pointer-drag-held")), "may still hold the left button"),
                               ((1, failed.format("pointer-drag-incomplete")), "stopped partway"),
                               ((1, failed.format("pointer-input-window")), "Nothing was sent"),
                               ((1, failed.format("pointer-input-format")), "update Guest Tools"),  # No drag support.
                               ((255, "unknown token: POINTERINPUT"), "update Guest Tools"),
                               ((1, "private detail"), "part of it may have happened"),
                               ((0, ""), "may still hold the left button"), ((), "may still hold the left button")]:
            before = len(self.sent)
            self.answer = lambda command: reply
            with self.subTest(reply=reply):
                error = self.result(*drag, status=reply[0] if reply and reply[0] else 1)["error"]
                self.assertIn(message, error)
                self.assertNotIn("private", error)
                self.assertEqual(len(self.sent), before + 1)
        sent = self.ctl.read_text()
        self.assertIn("--on", self.result(*drag[:2], status=1)["error"])
        self.assertEqual(self.ctl.read_text(), sent)

    def text_answer(self, *, unsupported=False, fail_at=None):
        def answer(command):
            verb, request, *rest = command.split()
            if len(self.sent) == fail_at:
                return None
            units = len(base64.b64decode(rest[0]).decode().encode("utf-16-le")) // 2
            if rest[1:] == ["S"]:
                return 0, f"BVTEXT_UNSUPPORTED {request}" if unsupported else f"BVTEXT_DISPATCHED {request} {units}"
            return 0, f"BVINPUT_INSERTED {request} {2 * units}"
        return answer

    def pieces(self):
        return [base64.b64decode(c.split()[2]).decode() for c in self.ctl.read_text().splitlines() if c.startswith("TEXTINPUT ")]

    def test_text_goes_in_whole_characters_with_crlf_kept_together(self):
        text = "\ufeff  한🙂\r\nsecond\rthird\n\n"
        self.answer = self.text_answer()
        result = self.result("text", "--stdin", stdin=text.encode())
        self.assertEqual((self.pieces(), result["confirmedCodepoints"]), ([text], len(text)))
        self.assertNotIn("second", str(result))
        for value in ("한" * 22000 + "🙂", "한" * 21845 + "\r\nX"):
            self.ctl.write_text("")
            self.sent.clear()
            self.result("text", "--stdin", stdin=value.encode())
            pieces = self.pieces()
            self.assertEqual("".join(pieces), value)
            self.assertTrue(all(len(p.encode()) <= 65536 for p in pieces))
            self.assertEqual(sum(p.count("\r\n") for p in pieces), value.count("\r\n"))

    def test_other_text_fields_get_the_text_as_keys_with_single_line_breaks(self):
        self.answer = self.text_answer(unsupported=True)
        self.assertEqual(self.result("text", "A한\r\n🙂\n")["confirmedCodepoints"], 6)
        self.assertEqual(self.pieces(), ["A한\r\n🙂\n", "A한\r🙂\n"])
        # Windows confirms keys as queued, not typed: little at a time, so what follows doesn't overtake much.
        self.ctl.write_text("")
        self.sent.clear()
        long = "한" * 999 + "\r\n" + "b" * 1500
        self.assertEqual(self.result("text", "--stdin", stdin=long.encode())["confirmedCodepoints"], len(long))
        self.assertEqual(self.pieces()[1:], ["한" * 999, "\r" + "b" * 998, "b" * 502])
        self.assertNotIn("INPUTCAPS", self.ctl.read_text())  # It would let go of keys a script holds.

    def test_short_text_receipts_do_not_confirm_or_continue_a_request(self):
        for direct in (True, False):
            def answer(command):
                _, request, *rest = command.split()
                if rest[1:] == ["S"]:
                    return 0, f"BVTEXT_DISPATCHED {request} 1" if direct else f"BVTEXT_UNSUPPORTED {request}"
                return 0, f"BVINPUT_INSERTED {request} 2"

            with self.subTest(direct=direct):
                self.ctl.write_text("")
                self.sent.clear()
                self.answer = answer
                result = self.result("text", "🙂" * 16385, status=1)
                self.assertEqual(result["confirmedCodepoints"], 0)
                self.assertIn("not replayed", result["error"])
                self.assertEqual(len(self.sent), 1 if direct else 2)

    def test_uncertain_text_reports_the_confirmed_prefix_and_is_not_replayed(self):
        first = "🙂" * 16384  # One 64 KiB chunk, 32768 UTF-16 units.
        self.answer = self.text_answer(fail_at=2)
        result = self.result("text", "--stdin", status=1, stdin=(first + "한").encode())
        self.assertEqual(result["confirmedCodepoints"], 16384)
        self.assertRegex(result["error"], "after 16384 confirmed codepoints.*not replayed.*Check Windows before retrying")
        self.assertEqual(self.pieces(), [first, "한"])
        # A restart between requests must not continue in the new session.
        self.ctl.write_text("")
        self.sent.clear()
        self.statuses, self.answer = 0, self.text_answer(unsupported=True)
        self.on_status = lambda count: count == 4 and self.write("BVAGENT re-READY guest\n")
        result = self.result("text", "--stdin", status=1, stdin=(first + "한").encode())
        self.assertEqual(result["confirmedCodepoints"], 1000)
        self.assertEqual(self.pieces(), [first, first[:1000]])

    def test_bad_text_is_never_sent(self):
        for data in (b"", b"secret\xff", b"secret" * 11000):
            self.assertNotIn("secret", self.result("text", "--stdin", status=1, stdin=data)["error"])
        self.assertEqual(self.ctl.read_text(), "")


class CaptureTests(Run):
    def test_second_display_capture_and_change_never_target_the_primary(self):
        path = self.root / "screen.png"
        missing = self.result("screenshot", path, "--display", "2", status=1)
        self.assertIn("second display", missing["error"])
        self.assertFalse(path.exists())
        other = self.logs / "display2.fb"
        other.write_bytes(frame(8))
        first = self.result("screenshot", path, "--display", "2", "--crop", "0,0,1,1")["metadata"]
        self.assertEqual((first["display"], first["sequence"], first["width"]), (2, 8, 1))
        conflict = self.result("screenshot", self.root / "conflict.png", "--display", "1", "--after-change", first["ref"], status=1)
        self.assertIn("already identifies", conflict["error"])
        pixels = bytearray(frame(10))
        pixels[64:67] = bytes([255, 0, 0])
        other.write_bytes(pixels)
        changed = self.result("screenshot", self.root / "changed.png", "--after-change", first["ref"])
        self.assertEqual(changed["metadata"]["display"], 2)
        self.assertEqual(changed["metadata"]["sequence"], 10)
        for ref in (first["ref"], changed["metadata"]["ref"]):
            for action in ("click:0x0", "scroll:1@0x0"):
                error = self.result("pointer", action, "--on", ref, status=1)["error"]
                self.assertIn("view only", error)
        self.assertEqual(self.ctl.read_bytes(), b"")
        self.assertEqual(self.vmm.read_bytes(), b"")

    def test_second_display_window_uses_its_desktop_origin_and_confirms_the_crop(self):
        path = self.root / "tile.png"
        (self.logs / "display2.fb").write_bytes(frame(8))
        box = "d2=-2,-1,2,1"
        def answer(command):
            self.write(f"BVAGENT {command} WIN 1 8 0 0 2 1 QQ== {place}\n"
                       f"BVAGENT {command} WIN 7 9 -1 -1 1 1 Qg== fg=1\nBVAGENT {command} WINEND\n")
        self.answer = answer
        for place in ["", "d2=bad", "d2=-2,-1,3,1", "d2=2,0,2,1"]:
            self.result("screenshot", path, "--display", "2", "--window", "7:9", status=1)
            self.assertFalse(path.exists())
        place = box
        shot = self.result("screenshot", path, "--display", "2", "--window", "7:9")["metadata"]
        self.assertEqual((shot["sequence"], shot["cropX"], shot["cropY"], shot["display"]), (8, 1, 0, 2))
        self.assertIn("/1,0,1,1/7:9/", shot["ref"])
        self.assertIn("view only", self.result("pointer", "click:0x0", "--on", shot["ref"], status=1)["error"])
        path.unlink()
        def moved(command):
            nonlocal place
            answer(command)
            place = "d2=-1,-1,2,1"
        self.answer = moved
        self.result("screenshot", path, "--display", "2", "--window", "7:9", status=1)
        self.assertFalse(path.exists())
        self.assertEqual(set(self.verbs()), {"WINLIST"})
        self.assertFalse(self.vmm.read_bytes())

    def test_an_empty_region_never_saves_the_whole_screen(self):
        for option in ("--window", "--crop"):
            with self.subTest(option=option):
                path = self.root / (option + ".png")
                self.result("screenshot", path, option, "", status=1)
                self.assertFalse(path.exists())
        self.assertEqual(self.ctl.read_bytes(), b"")

    def test_crop_metadata_and_exclusive_write(self):
        path = self.root / "secret.png"
        for crop in ("0,0,1", "0,0,0,1", "-1,0,1,1", "1,0,2,1"):
            self.assertIn("crop", self.result("screenshot", path, "--crop=" + crop, status=1)["error"].lower())
            self.assertFalse(path.exists())
        result = self.result("screenshot", path, "--crop", "1,0,1,1")
        self.assertRegex(result["metadata"].pop("ref"), "/2x1/1,0,1,1/-/[0-9a-f]{64}$")
        self.assertEqual(result, dict(output=str(path), metadata=dict(
            width=1, height=1, sequence=2, scope="last-published-2d-frame", sourceWidth=2, sourceHeight=1, cropX=1, cropY=0)))
        original = path.read_bytes()
        self.assertTrue(original.startswith(b"\x89PNG"))
        self.assertNotIn("secret", self.result("screenshot", path, status=1)["error"])
        self.assertEqual(path.read_bytes(), original)
        # The original, non-flagged screenshot command already printed flat JSON.
        path.unlink()
        with patch("sys.stdout", new=io.StringIO()) as out:
            self.assertEqual(vmctl.main(["screenshot", "work", str(path)]), 0)
        plain = json.loads(out.getvalue())
        self.assertIn("/full/", plain.pop("ref"))
        self.assertEqual(plain, dict(width=2, height=1, sequence=2, scope="last-published-2d-frame", output=str(path)))

    def test_window_capture_discards_pixels_if_the_window_changed(self):
        app = "WIN 7 9 0 0 1 1 QQ== fg=1"
        path = self.root / "tile.png"
        for second in ("WIN 7 8 0 0 1 1 QQ== fg=1", "WIN 7 9 1 0 1 1 QQ== fg=1", "WIN 7 9 0 0 1 1 QQ==", app + " min=1",
                       app + " pop=1", app + "\nWIN 8 9 0 0 1 1 QQ== fg=1 pop=1", app):
            self.sent.clear()
            self.ctl.write_text("")
            self.answer = lambda command: self.write("".join(
                f"BVAGENT {command} {row}\n" for row in (app if len(self.sent) == 1 else second).split("\n") + ["WINEND"]))
            with self.subTest(second=second):
                result = self.result("screenshot", path, "--window", "7:9", status=int(second != app))
                self.assertEqual(path.exists(), second == app)
        self.assertIn("/0,0,1,1/7:9/", result["metadata"]["ref"])

    def test_no_picture_yet_says_so(self):
        for data in (frame()[:-1], b""):
            self.display.write_bytes(data)
            self.assertIn("no complete picture yet", self.result("screenshot", self.root / "x.png", status=1)["error"])
        self.display.unlink()
        self.assertIn("no complete picture yet", self.result("screenshot", self.root / "x.png", status=1)["error"])


if __name__ == "__main__":
    unittest.main()
