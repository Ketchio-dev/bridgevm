#!/usr/bin/env python3
"""Exercise CLI correlation, failed-run protection and real framebuffer bytes."""
import io
import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import vmctl
from vmctl_frame import CropError, NoChange, capture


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
        _, result = capture(io.BytesIO(header + pixels), crop=(1, 1, 2, 2), include_digest=True, digest_prefix=b"run")
        rgb = bytes([12, 11, 10, 16, 15, 14, 22, 21, 20, 26, 25, 24])
        self.assertEqual(result["rgbDigest"], hashlib.sha256(b"run" + rgb).hexdigest())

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
            baseline = capture(io.BytesIO(frame()), crop=crop, include_digest=True, digest_prefix=b"run")[1]["rgbDigest"]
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
                    capture(source, 0.025, crop=crop, after_digest=baseline, expected_size=(2, 1), digest_prefix=b"run")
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

    def test_wait_checks_continuity_even_while_the_writer_is_busy(self):
        baseline = capture(io.BytesIO(frame()), include_digest=True)[1]["rgbDigest"]
        for sequence in (2, 3):  # repeated frame and writer holding the seqlock
            now = 0

            def sleep(delay):
                nonlocal now
                now += delay

            check = Mock(side_effect=[None, RuntimeError("source changed")])
            with self.subTest(sequence=sequence), patch("vmctl_frame.time.monotonic", side_effect=lambda: now), \
                    patch("vmctl_frame.time.sleep", side_effect=sleep):
                with self.assertRaisesRegex(RuntimeError, "source changed"):
                    capture(io.BytesIO(frame(sequence)), 3, after_digest=baseline, check=check)
                self.assertGreaterEqual(now, 1)
                self.assertLess(now, 2.1)
                check.assert_called_with()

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


class FrameSizeTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "logs/hvf/display.fb"
        self.path.parent.mkdir(parents=True)
        self.path.write_bytes(frame())
        self.session = dict(ownership="owned", configurationMatch="same", connectionState="booting", standardAutomationPaths=True,
                            guestServiceStarted=False, ownedProcess=dict(token="run", processID=os.getpid()))
        self.inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": directory.name}]}

    def query(self, *, final=None, width=None):
        ok = width is not None
        calls = []

        def native(options, command, vm, *, query, timeout):
            self.assertTrue(query and 0 < timeout <= 1)
            calls.append(command)
            if command == "inspect":
                return self.inventory
            self.assertEqual(command, "status")
            if final and calls.count("status") == 3:
                final()
            return {"appInstanceID": "app", "sessions": [self.session]}

        with patch.object(vmctl, "native", native), patch.object(vmctl.Guest, "run", side_effect=AssertionError), \
                patch("sys.stdout", new=io.StringIO()) as out, patch("sys.stderr", new=io.StringIO()) as err:
            self.assertEqual(vmctl.main(["--timeout", "1", "frame-size", "work", "--json"]), 0 if ok else 1)
        self.assertEqual(err.getvalue(), "")
        result = json.loads(out.getvalue())
        expected = dict(schema="bridgevm.vmctl.v1", command="frame-size", vm="work", ok=ok, exitCode=0 if ok else 1)
        if ok:
            self.assertEqual(calls, ["status", "inspect", "status", "status"])
            expected["metadata"] = dict(scope="last-published-2d-frame", width=width, height=1)
        else:
            self.assertNotIn(str(self.path.parent), result.pop("error"))
        self.assertEqual(result, expected)

    def test_header_only_without_guest_service(self):
        class HeaderOnly(io.FileIO):
            def read(self, n=-1):
                if n < 0 or self.tell() + n > 64:
                    raise AssertionError("pixel read")
                return super().read(n)

        def open_header(fd, mode, buffering):
            self.assertEqual((mode, buffering), ("rb", 0))
            return HeaderOnly(fd, mode)

        with patch.object(vmctl.os, "fdopen", open_header), patch.object(vmctl, "capture", side_effect=AssertionError):
            self.query(width=2)
            self.session.update(connectionState="connected", paused=True)
            self.query(width=2)
        self.assertEqual(self.path.read_bytes(), frame())

    def test_only_owned_hvf_opens_the_framebuffer(self):
        with patch.object(vmctl, "regular", side_effect=AssertionError):
            del self.session["standardAutomationPaths"]
            self.query()
            self.session.update(standardAutomationPaths=False)
            self.query()
            self.session.update(standardAutomationPaths=True, ownership="attached-observation")
            self.query()
            self.session.update(ownership="owned", pendingStart=True)
            self.query()
            self.session.pop("pendingStart")
            self.inventory["records"][0]["backendKind"] = "other"
            self.query()

    def test_requires_current_run_and_same_file_through_final_status(self):
        self.query(final=lambda: self.session.update(pendingStart=True))
        self.session.pop("pendingStart")
        self.query(final=lambda: self.session.update(lastOwnedExit={"process": self.session["ownedProcess"]}))
        self.session.pop("lastOwnedExit")
        self.query(final=lambda: self.session["ownedProcess"].update(token="new"))
        replacement = self.path.with_suffix(".other")
        replacement.write_bytes(frame())
        self.query(final=lambda: replacement.replace(self.path))
        self.path.rename(replacement)
        self.path.symlink_to(replacement)
        self.query()

    def test_rechecks_the_publication_after_the_final_status(self):
        self.query(final=lambda: self.path.write_bytes(frame(sequence=4, width=1)), width=1)
        self.query(final=lambda: self.path.write_bytes(frame(sequence=0)))

    def test_unpublished_incomplete_busy_or_late_is_not_a_size(self):
        for data in (frame(sequence=0), frame()[:-1]):
            self.path.write_bytes(data)
            self.query()
        with patch.object(vmctl.time, "monotonic", return_value=0) as clock:
            def expire(*args):
                clock.return_value += 2

            self.path.write_bytes(frame())
            with patch.object(vmctl.time, "sleep", side_effect=expire):
                self.query(final=lambda: self.path.write_bytes(frame(sequence=1)))
            self.path.write_bytes(frame())
            self.query(final=expire)

    def test_plain_failure_does_not_disclose_native_diagnostics(self):
        failure = SimpleNamespace(returncode=1, stderr="/private/bundle", stdout="")
        with patch.object(vmctl.subprocess, "run", return_value=failure), patch("sys.stderr", new=io.StringIO()) as err:
            self.assertEqual(vmctl.main(["frame-size", "work"]), 1)
        self.assertNotIn("/private", err.getvalue())


class NativeCommandTests(unittest.TestCase):
    def test_option_like_vm_ids_and_duplicate_libraries_fail_before_dispatch(self):
        for args in (
            ["pause", "--", "--help"],
            ["resume", "--", "--json"],
            ["status", "--", "-"],
            ["exec", "--", "-h"],
            ["wait-guest", "--", "--json"],
            ["--library", "/A", "--library=/B", "pause", "dev", "--json"],
            ["--library=/A", "resume", "dev", "--library", "/B"],
        ):
            with self.subTest(args=args), patch.object(vmctl.subprocess, "run") as run:
                with patch("sys.stderr", new=io.StringIO()) as error, self.assertRaises(SystemExit) as raised:
                    vmctl.main(args)
                self.assertEqual(raised.exception.code, 2)
                self.assertIn("usage:", error.getvalue())
                run.assert_not_called()

    def test_separator_protects_guest_text_without_disabling_real_flags(self):
        args = ["--library=/A/--library=/B", "text", "--", "pause", "--help"]
        options = vmctl.parser().parse_args(args)
        self.assertEqual((options.library, options.vm, options.value), ("/A/--library=/B", "pause", "--help"))

    def test_keyboard_guidance_shows_text_for_digits_and_paired_cli_holds(self):
        with patch("sys.stdout", new=io.StringIO()) as out, self.assertRaises(SystemExit) as done:
            vmctl.main(["key", "--help"])
        self.assertEqual(done.exception.code, 0)
        help_text = " ".join(out.getvalue().split())
        for example in ("text MY_VM 7", "ctrl+7", "down:ctrl", "up:ctrl"):
            self.assertIn(example, help_text)

    def test_text_requires_exactly_one_source_before_dispatch(self):
        for args in (["text", "work"], ["text", "work", "literal", "--stdin"], ["text", "--stdin", "work", "literal"]):
            with self.subTest(args=args), patch.object(vmctl, "Guest") as guest, patch("sys.stderr", io.StringIO()):
                with self.assertRaises(SystemExit) as raised:
                    vmctl.main(args)
                self.assertEqual(raised.exception.code, 2)
                guest.assert_not_called()
        literal = vmctl.parser().parse_args(["text", "--json", "work", "--", "--stdin"])
        self.assertEqual((literal.json, literal.stdin, literal.value), (True, False, "--stdin"))

    def test_command_key_forwards_one_explicit_mode_without_input_or_replay(self):
        command = ["set-command-key", "개발-vm"]
        for mode, flags, status in (("mac", [], 0), ("windows", ["--json"], 1)):
            args = [*command, "--command-key", mode, *flags]
            with patch.object(vmctl.subprocess, "run", return_value=SimpleNamespace(returncode=status)) as run:
                self.assertEqual(vmctl.main(["--bridgevm", "bridgevm", "--library", "/VM library", *args]), status)
                run.assert_called_once_with(["bridgevm", "app", *args, "--library", "/VM library"],
                                            capture_output=False, text=True, check=False)
        for flags in ([], ["--command-key", "Mac"], ["--command-key", "win"], ["--command-key", "mac "],
                      ["--command", "mac"], ["--command-key", "mac", "--command-key=windows"]):
            with self.subTest(flags=flags), patch.object(vmctl.subprocess, "run") as run, patch("sys.stderr", io.StringIO()):
                with self.assertRaises(SystemExit) as raised:
                    vmctl.main([*command, *flags])
                self.assertEqual(raised.exception.code, 2)
                run.assert_not_called()

    def test_startup_resolution_requires_one_explicit_picker_mode_or_auto(self):
        args = ["set-resolution", "개발-vm", "--resolution", "auto", "--json"]
        with patch.object(vmctl.subprocess, "run", return_value=SimpleNamespace(returncode=1)) as run:
            self.assertEqual(vmctl.main(["--bridgevm", "bridgevm", *args]), 1)
            for bad in (args[:2], args[:3] + ["3034x1862"], args + ["--resolution=1920x1080"]):
                with patch("sys.stderr", io.StringIO()), self.assertRaises(SystemExit) as raised:
                    vmctl.main(bad)
                self.assertEqual(raised.exception.code, 2)
            run.assert_called_once_with(["bridgevm", "app", *args], capture_output=False, text=True, check=False)

    def test_toggle_selection_is_explicit_and_never_replayed(self):
        for name in ("network", "durable-disk-writes", "auto-start", "retina", "hardware-cursor"):
            args = ["set-" + name, "개발-vm", "--" + name, "off", "--json"]
            with self.subTest(name=name), patch.object(vmctl.subprocess, "run", return_value=SimpleNamespace(returncode=1)) as run:
                self.assertEqual(vmctl.main(["--bridgevm", "bridgevm", *args]), 1)
                with patch("sys.stderr", io.StringIO()), self.assertRaises(SystemExit) as raised:
                    vmctl.main([*args, "--" + name, "on"])
                self.assertEqual(raised.exception.code, 2)
                run.assert_called_once_with(["bridgevm", "app", *args], capture_output=False, text=True, check=False)

    def test_retina_is_an_explicit_saved_toggle_not_a_guest_resize(self):
        args = ["set-retina", "개발-vm"]
        with patch.object(vmctl.subprocess, "run", return_value=SimpleNamespace(returncode=0)) as run:
            for flags in ([], ["--retina", "auto"], ["--retina", "true"], ["--ret", "off"]):
                with patch("sys.stderr", io.StringIO()), self.assertRaises(SystemExit) as error:
                    vmctl.main([*args, *flags])
                self.assertEqual(error.exception.code, 2)
            self.assertEqual(vmctl.main(["--bridgevm", "bridgevm", "--library", "/VM library", *args, "--retina", "on"]), 0)
            run.assert_called_once_with(["bridgevm", "app", *args, "--retina", "on", "--library", "/VM library"],
                                        capture_output=False, text=True, check=False)

    def test_set_resources_rejects_duplicate_values_before_dispatch(self):
        args = ["set-resources", "work", "--cpus", "2", "--memory-mib", "4096"]
        for extra in (["--cpus=7"], ["--memory-mib", "8192"]):
            with self.subTest(extra=extra), patch.object(vmctl.subprocess, "run") as run:
                with patch("sys.stderr", io.StringIO()), self.assertRaises(SystemExit) as raised:
                    vmctl.main([*args, *extra])
                self.assertEqual(raised.exception.code, 2)
                run.assert_not_called()

    def test_set_resources_forwards_both_values_once_even_on_failure(self):
        args = ["set-resources", "개발-vm", "--cpus", "3", "--memory-mib", "4096", "--json"]
        with patch.object(vmctl.subprocess, "run", return_value=SimpleNamespace(returncode=1)) as run:
            self.assertEqual(vmctl.main(["--bridgevm", "bridgevm", "--library", "/VM library", *args]), 1)
            run.assert_called_once_with(["bridgevm", "app", *args, "--library", "/VM library"],
                                        capture_output=False, text=True, check=False)

    def test_native_diagnostics_forward_without_starting_anything(self):
        for args in (["doctor"], ["install-status", "개발-vm"]):
            with self.subTest(args=args), patch.object(vmctl.subprocess, "run") as run:
                run.return_value.returncode = 1
                self.assertEqual(vmctl.main(["--bridgevm", "bridgevm", "--library", "/VM library", *args, "--json"]), 1)
                run.assert_called_once_with(["bridgevm", "app", *args, "--json", "--library", "/VM library"],
                                            capture_output=False, text=True, check=False)
        for args in (["doctor", "extra"], ["install-status"], ["install-status", "--", "--help"]):
            with self.subTest(args=args), patch("sys.stderr", io.StringIO()), patch.object(vmctl.subprocess, "run") as run:
                with self.assertRaises(SystemExit) as raised:
                    vmctl.main(args)
                self.assertEqual(raised.exception.code, 2)
                run.assert_not_called()

    def test_pause_and_resume_forward_once_and_return_the_app_exit_code(self):
        for verb in ("pause", "resume"):
            with self.subTest(verb=verb), patch.object(vmctl.subprocess, "run") as run:
                run.return_value.returncode = 23
                args = ["--bridgevm", "bridgevm", "--library", "/owned library", verb, "개발-vm", "--json"]
                self.assertEqual(vmctl.main(args), 23)
                run.assert_called_once_with(
                    ["bridgevm", "app", verb, "개발-vm", "--json", "--library", "/owned library"],
                    capture_output=False, text=True, check=False,
                )


class FailureTextTests(unittest.TestCase):
    """A failed query printed the status JSON or an internal phrase instead of what to do."""

    def test_an_empty_library_never_selects_the_default_library(self):
        # e.g. an unset shell variable in --library "$TEST_LIBRARY". The native CLI rejects "".
        with patch.object(vmctl.subprocess, "run", return_value=SimpleNamespace(returncode=2)) as run:
            self.assertEqual(vmctl.main(["--library=", "stop", "work"]), 2)
            self.assertEqual(run.call_args.args[0][-2:], ["--library", ""])

    def test_a_failed_json_query_says_what_the_plain_command_says(self):
        options = SimpleNamespace(bridgevm="bridgevm", library=None)
        failed = SimpleNamespace(returncode=1, stdout='{\n  "unavailableReason" : "ownerUnavailable"\n}', stderr="")
        plain = SimpleNamespace(returncode=1, stdout="BridgeVM isn't open. Open BridgeVM, then try again.\n", stderr="")
        with patch.object(vmctl.subprocess, "run", side_effect=[failed, plain]) as run:
            with self.assertRaises(vmctl.ControlError) as raised:
                vmctl.native(options, "status", "work", query=True)
        self.assertEqual(str(raised.exception), "BridgeVM isn't open. Open BridgeVM, then try again.")
        self.assertEqual(run.call_args_list[1].args[0], ["bridgevm", "app", "status", "work"])

    def test_a_vm_that_is_not_running_says_how_to_start_it(self):
        guest = vmctl.Guest.__new__(vmctl.Guest)
        guest.options = SimpleNamespace(vm="work", command="exec")
        with patch.object(vmctl, "native", return_value={"sessions": []}):
            with self.assertRaises(vmctl.ControlError) as raised:
                guest.current()
        self.assertIn("Start it with: vmctl.py start work", str(raised.exception))


class WaitGuestTests(unittest.TestCase):
    def status(self, app="app", token="run", **fields):
        session = dict(ownership="owned", configurationMatch="same", connectionState="connected",
                       ownedProcess={"token": token, "processID": os.getpid()})
        session.update(fields)
        return SimpleNamespace(returncode=0, stdout=json.dumps({"appInstanceID": app, "sessions": [session]}))

    def test_only_polls_status_until_service_start_not_just_hello(self):
        replies = [self.status(connectionState="booting", guestServiceStarted=False),
                   self.status(guestServiceStarted=False), self.status(guestServiceStarted=True)]
        args = ["--bridgevm", "bridgevm", "--library", "/my library", "--timeout", "120", "wait-guest", "work"]
        with patch.object(vmctl.subprocess, "run", side_effect=replies) as run, patch.object(vmctl.time, "sleep"), \
                patch.object(vmctl, "regular") as channel, patch("sys.stdout", new=io.StringIO()) as out:
            self.assertEqual(vmctl.main(args), 0)
        self.assertIn("service started", out.getvalue())
        channel.assert_not_called()
        expected = ["bridgevm", "app", "status", "work", "--library", "/my library", "--json"]
        self.assertEqual([call.args[0] for call in run.call_args_list], [expected] * 3)

    def test_wait_stops_on_replacement_pause_exit_or_loss_of_ownership(self):
        initial = self.status(connectionState="booting", guestServiceStarted=False)
        # An exited runner may still be marked owned during teardown.
        exit_record = {"process": {"token": "run", "processID": os.getpid()}}
        for change, message in [({"app": "new"}, "run changed"), ({"token": "new"}, "run changed"),
                                ({"paused": True, "suspending": True}, "suspended"),
                                ({"paused": True}, "Resume"), ({"connectionState": "stopping"}, "Check its status"),
                                ({"lastOwnedExit": exit_record}, "Check its status"),
                                ({"ownership": "attached-observation"}, "isn't running"),
                                ({"configurationMatch": "different"}, "settings changed")]:
            replies = [initial, self.status(guestServiceStarted=True, **change)]
            with self.subTest(change=change), patch.object(vmctl.subprocess, "run", side_effect=replies), \
                    patch.object(vmctl.time, "sleep"), patch("sys.stderr", new=io.StringIO()) as error:
                self.assertEqual(vmctl.main(["wait-guest", "work"]), 1)
                self.assertIn(message, error.getvalue())

    def test_older_connection_is_not_proof_of_service_start(self):
        with patch.object(vmctl.subprocess, "run", side_effect=[self.status(), self.status()]), \
                patch("sys.stderr", new=io.StringIO()) as error:
            self.assertEqual(vmctl.main(["wait-guest", "work"]), 1)
            self.assertIn("Update BridgeVM", error.getvalue())
            guest = vmctl.Guest.__new__(vmctl.Guest)
            guest.options = vmctl.parser().parse_args(["exec", "work"])
            self.assertEqual(guest.current(), ("app", "run", os.getpid()))

    def test_status_subprocess_gets_only_the_remaining_wait_deadline(self):
        replies = [self.status(guestServiceStarted=False), subprocess.TimeoutExpired("status", 1)]
        with patch.object(vmctl.subprocess, "run", side_effect=replies) as run, patch.object(vmctl.time, "sleep"), \
                patch.object(vmctl.time, "monotonic", side_effect=[0, 0, 2, 3]), \
                patch("sys.stderr", new=io.StringIO()) as error:
            self.assertEqual(vmctl.main(["--timeout", "4", "wait-guest", "work"]), 1)
        self.assertIn("Timed out", error.getvalue())
        self.assertEqual([c.kwargs["timeout"] for c in run.call_args_list], [4, 1])


class GuestJSONTests(unittest.TestCase):
    def result(self, args, status=0, stdin=""):
        data = stdin.encode("utf-8") if isinstance(stdin, str) else stdin
        stream = io.TextIOWrapper(io.BytesIO(data), encoding="utf-8")
        with patch("sys.stdin", stream), patch("sys.stdout", new=io.StringIO()) as out, \
                patch("sys.stderr", new=io.StringIO()) as err:
            self.assertEqual(vmctl.main([*args, "--json"]), status)
        self.assertEqual(err.getvalue(), "")
        self.assertEqual(len(out.getvalue().splitlines()), 1)
        value = json.loads(out.getvalue())
        self.assertEqual(value.pop("schema"), "bridgevm.vmctl.v1")
        self.assertEqual(value.pop("vm"), "work")
        self.assertEqual(value.pop("command"), args[0])
        self.assertIs(value.pop("ok"), status == 0)
        self.assertEqual(value.pop("exitCode"), status)
        return value

    def test_caret_requires_negotiated_support_and_exactly_one_bounded_answer(self):
        core = "BVINPUT_CAPS caps 3 TEXTINPUT KEYINPUT POINTERINPUT 65536"
        marker = "BVINPUT_TEXT caps CARET"
        with patch.object(vmctl, "Guest") as guest:
            run = guest.return_value.run
            for caps in (core, marker + "\n" + core, core + "\nBVINPUT_TEXT other CARET", marker):
                with self.subTest(caps=caps), patch.object(vmctl.uuid, "uuid4", return_value="caps"):
                    run.reset_mock()
                    run.return_value = 0, caps
                    self.assertEqual(set(self.result(["caret", "work"], 1)), {"error"})
                    run.assert_called_once_with("INPUTCAPS caps")
            for answer in ("BVCARET 0 1 0 0", "BVCARET 1 2 -1 4", "BVCARET 16385 0 1 1", "BVCARET ١ 2 3 4",
                           "BVCARET 1  2 3 4", "BVCARET 000001 2 3 4", "BVCARET none\nBVCARET none", "private"):
                with self.subTest(answer=answer), patch.object(vmctl.uuid, "uuid4", side_effect=["caps", "query"]):
                    run.reset_mock()
                    run.side_effect = [(0, core + "\n" + marker), (0, answer)]
                    result = self.result(["caret", "work"], 1)
                    self.assertEqual(set(result), {"error"})
                    self.assertNotIn(answer, result["error"])
                    self.assertEqual(run.call_count, 2)
                    run.assert_called_with("CARET query")

    def test_caret_does_not_expose_native_errors_or_retry_in_plain_mode(self):
        failure = SimpleNamespace(returncode=1, stderr="", stdout="private")
        with patch.object(vmctl.subprocess, "run", return_value=failure) as run, \
                patch("sys.stdout", new=io.StringIO()) as out, patch("sys.stderr", new=io.StringIO()) as err:
            self.assertEqual(vmctl.main(["caret", "work"]), 1)
            run.assert_called_once()
            self.assertEqual(out.getvalue(), "")
            self.assertNotIn("private", err.getvalue())
        for status in (WaitGuestTests().status(), WaitGuestTests().status(guestServiceStarted=False),
                       WaitGuestTests().status(guestServiceStarted=True, paused=True)):
            with patch.object(vmctl.subprocess, "run", return_value=status) as run:
                self.assertEqual(set(self.result(["caret", "work"], 1)), {"error"})
                run.assert_called_once()

    def test_caret_rejects_restarts_replacement_and_duplicate_frames_through_final_status(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            (bundle / "logs/hvf").mkdir(parents=True)
            (bundle / "metadata").mkdir()
            log, ctl = bundle / "logs/hvf/run.log", bundle / "metadata/hvf.ctl"
            inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": directory}]}

            def current(*, after_reply=False):
                phase = len(ctl.read_text().splitlines())
                if not after_reply and phase == 1 and change == "gap restart":
                    with log.open("a") as out:
                        out.write("PSCI SYSTEM_RESET: reboot 1/2\n")
                if after_reply:
                    if change == ("caps split" if phase == 1 else "answer split"):
                        with log.open("a") as out:
                            out.write("READY guest\r\n")
                    if phase == 2:
                        if change == "run":
                            return "app", "new", os.getpid()
                        if change == "log":
                            log.rename(bundle / "previous")
                            log.touch()
                        if change == "truncated":
                            log.write_bytes(b"")
                return "app", "run", os.getpid()

            def reply(_):
                command = ctl.read_text().splitlines()[-1]
                verb, request = command.split()
                caps = verb == "INPUTCAPS"
                body = (f"BVINPUT_CAPS {request} 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\r\n"
                        f"| BVINPUT_TEXT {request} CARET" if caps else "BVCARET 16384 0 0 1")
                status = 255 if not caps and change == "failed" else 0
                frame = f"BVAGENT CMD {command} exit={status}\r\n| {body}\r\nBVAGENT END {command}\r\n"
                with log.open("a") as out:
                    if change == "initial split" and caps:
                        out.write("start t=1\n")
                    out.write("BVAGENT CMD CARET old exit=0\n| BVCARET none\nBVAGENT END CARET old\n")
                    out.write(frame)
                    if change == ("caps split" if caps else "answer split"):
                        out.write("BVAGENT re-")
                    if change == ("duplicate caps" if caps else "duplicate answer"):
                        out.write("x" * 65536 + "\n" + frame)
                    if not caps and change == "unfinished":
                        out.write("PSCI SYSTEM_RESET: reboot 1/")

            before_query = ("initial split", "caps split", "duplicate caps", "gap restart")
            for change in (*before_query, "success", "answer split", "log", "truncated", "run", "failed",
                           "duplicate answer", "unfinished"):
                log.write_text("BVAGENT SERVICE " if change == "initial split" else "")
                ctl.write_text("")
                with self.subTest(change=change), patch.object(vmctl, "native", return_value=inventory), \
                        patch.object(vmctl.Guest, "current", side_effect=current), patch.object(vmctl.time, "sleep", side_effect=reply):
                    result = self.result(["caret", "work"], int(change != "success"))
                    if change == "success":
                        self.assertEqual(result["caret"], dict(x=16384, y=0, width=0, height=1))
                    else:
                        self.assertEqual(set(result), {"error"})
                    verbs = [line.split()[0] for line in ctl.read_text().splitlines()]
                    self.assertEqual(verbs, ["INPUTCAPS"] if change in before_query else ["INPUTCAPS", "CARET"])

    def test_input_capabilities_reports_only_correlated_extensions_without_sending_input(self):
        def answer(command):
            self.assertRegex(command, r"^INPUTCAPS [0-9a-f-]{36}$")
            request = command.split()[1]
            return 0, "\r\n".join([
                f"BVINPUT_KEYS {request} HOLD",  # before the core marker
                f"BVINPUT_CAPS {request} 3 POINTERINPUT  TEXTINPUT KEYINPUT 65536 FUTURE",
                "BVINPUT_POINTER other MODIFIERS", f"BVINPUT_KEYS {request} PRINTSCREEN extra",
                f"BVINPUT_POINTER {request} DOUBLECLICK",
                f"BVINPUT_CHORDS {request} MODIFIER_CHORDS", f"BVINPUT_POINTER {request} XBUTTONS",
                f"BVINPUT_TEXT {request} QUEUED_DISPATCH", f"BVINPUT_TEXT {request} QUEUED_DISPATCH",
                f"BVINPUT_NEW {request} private", "private guest diagnostic"])

        with patch.object(vmctl, "Guest") as guest:
            run = guest.return_value.run
            run.side_effect = answer
            result = self.result(["input-capabilities", "work"])
            run.assert_called_once()
            self.assertNotIn(run.call_args.args[0].split()[1], str(result))
        self.assertEqual(result["inputCapabilities"], {
            "version": 3, "actions": ["text", "key", "pointer"], "maxPayloadBytes": 65536,
            "flags": dict(shiftEnterSpace=False, ctrlShiftChords=False, modifierChords=True, printScreen=False,
                          keyHold=False, scrollUnits=False, pointerModifiers=False, middleButton=False,
                          xButtons=True, doubleClick=True, caret=False, queuedTextDispatch=True, drag=False)})
        self.assertNotIn("private", str(result))
        self.assertNotIn("FUTURE", str(result))

    def test_input_capabilities_rejects_bad_core_or_failed_query_without_fallback(self):
        core = "BVINPUT_CAPS req 3 TEXTINPUT KEYINPUT POINTERINPUT 65536"
        for code, reply in [(0, ""), (0, core.replace("req", "other")), (0, core.replace(" 3 ", " 2 ")),
                            (0, core.replace("KEYINPUT", "")), (0, core.replace("65536", "1024")),
                            (0, core + " 4096"), (0, core + "\n" + core), (0, core + " x" * 256),
                            (0, core + " KEYINPUT"), (0, core + "\nBVINPUT_CAPS_FAILED unavailable"),
                            (1, core), (255, "unknown token: private")]:
            with self.subTest(code=code, reply=reply), patch.object(vmctl, "Guest") as guest, \
                    patch.object(vmctl.uuid, "uuid4", return_value="req"):
                run = guest.return_value.run
                run.return_value = code, reply
                result = self.result(["input-capabilities", "work"], code or 1)
                run.assert_called_once_with("INPUTCAPS req")
                self.assertEqual(set(result), {"error"})
                self.assertNotIn("private", result["error"])

    def test_input_capabilities_checks_the_exact_envelope_and_observed_restarts(self):
        guest = vmctl.Guest.__new__(vmctl.Guest)
        guest.options = SimpleNamespace(timeout=1, command="input-capabilities")
        guest.identity = ("app", "run", os.getpid())
        receipt = (b"BVAGENT CMD INPUTCAPS other exit=1\n| private\nBVAGENT END INPUTCAPS other\n"
                   b"BVAGENT CMD INPUTCAPS req exit=0\r\n| BVINPUT_CAPS req 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\r\n"
                   b"| BVAGENT READY not a restart\n| BVINPUT_TEXT req CARET\nBVAGENT END INPUTCAPS req\n")
        with tempfile.TemporaryDirectory() as directory, patch.object(guest, "check"):
            path = Path(directory) / "run.log"
            path.write_bytes(receipt)
            with path.open("rb") as log:
                code, output = guest.reply(log, path, "INPUTCAPS req")
                self.assertEqual(code, 0)
                self.assertTrue(output.startswith("BVINPUT_CAPS req "))
            path.write_bytes(receipt + receipt)
            with path.open("rb") as log, self.assertRaisesRegex(vmctl.ControlError, "Conflicting"):
                guest.reply(log, path, "INPUTCAPS req")
            for restart in [b"BVAGENT re-READY guest\r\n", b"BVAGENT READY\n", b"PSCI SYSTEM_RESET: reboot 1/2\n"]:
                path.write_bytes(receipt + restart)
                with path.open("rb") as log, self.assertRaisesRegex(vmctl.ControlError, "restarted"):
                    guest.reply(log, path, "INPUTCAPS req")

    def test_input_capabilities_text_never_exposes_guest_output(self):
        with patch.object(vmctl, "Guest") as guest, patch.object(vmctl.uuid, "uuid4", return_value="req"), \
                patch("sys.stdout", new=io.StringIO()) as out, patch("sys.stderr", new=io.StringIO()) as err:
            guest.return_value.run.side_effect = [
                (0, "BVINPUT_CAPS req 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\nBVINPUT_TEXT req CARET\nprivate"),
                (1, "private")]
            self.assertEqual(vmctl.main(["input-capabilities", "work"]), 0)
            self.assertEqual(vmctl.main(["input-capabilities", "work"]), 1)
            self.assertIn("Reported extensions: caret", out.getvalue())
            self.assertIn("Guest Tools", err.getvalue())
            self.assertNotIn("private", out.getvalue() + err.getvalue())

    @staticmethod
    def app_row(name, app_id):
        return "|".join(base64.b64encode(s.encode()).decode() for s in (name, app_id))

    def test_apps_decodes_start_menu_rows_and_skips_unsafe_or_duplicate_entries(self):
        app_id = r"{6D809377-6AF0-444B-8957-A3773F02200E}\한글\Notepad++.exe"
        rows = [self.app_row("  한\x1b글\u202e🙂  ", app_id), self.app_row("duplicate", app_id.upper()),
                "%%%|QUJD", "/w==|QUJD", self.app_row("x" * 257, "Other"),
                self.app_row("Bad ID", r"C:\private\bad.exe"), self.app_row("Bad ID", r"..\bad.exe")]
        with patch.object(vmctl, "Guest") as guest:
            run = guest.return_value.run
            run.side_effect = [(0, "\r\n".join(rows)), (0, "")]
            result = self.result(["apps", "work"])
            self.assertEqual(result["apps"], [{"id": app_id, "name": "한글🙂"}])
            self.assertNotIn("private", str(result))
            self.assertEqual(self.result(["apps", "work"])["apps"], [])
            questions = [call.args[0] for call in run.call_args_list]
            self.assertEqual(len(set(questions)), 2)
            for question in questions:
                self.assertRegex(question, r"^STARTAPPS [0-9a-f-]{36}$")

    def test_launch_requires_an_exact_fresh_app_id_and_an_explicit_receipt(self):
        app_id = "Vendor.Calculator_123!App"
        row = self.app_row("Calculator", app_id)
        for supplied, listing, reply, status, requested in [
            (app_id, (0, row), (0, "BVSTARTAPP ok\r\n"), 0, True),
            ("Calculator", (0, row), None, 1, False), (app_id.lower(), (0, row), None, 1, False),
            (app_id, (0, ""), None, 1, False), (app_id, (7, "private"), None, 7, False),
            (app_id, (0, "<base64 decode error: private>"), None, 1, False),
            ("../private", (0, self.app_row("Unsafe", "../private")), None, 1, False),
            (app_id, vmctl.ControlError("Timed out waiting for guest reply."), None, 1, False),
            (app_id, (255, "private"), None, 255, False),
            (app_id, (0, row), (255, "private"), 255, False),
            (app_id, (0, row), (1, "BVSTARTAPP refused"), 1, False),
            (app_id, (0, row), (1, "BVSTARTAPP failed\r\n"), 1, False),
            (app_id, (0, row), (0, "BVSTARTAPP ok\nprivate"), 1, None),
            (app_id, (0, row), (9, "BVSTARTAPP ok"), 9, None),
            (app_id, (0, row), (0, ""), 1, None),
            (app_id, (0, row), (0, "BVSTARTAPP ok\n\n"), 1, None),
        ]:
            with self.subTest(supplied=supplied, reply=reply), patch.object(vmctl, "Guest") as guest, \
                    patch.object(vmctl.uuid, "uuid4", side_effect=["list-id", "launch-id"]):
                run = guest.return_value.run
                run.side_effect = [listing, reply]
                result = self.result(["launch-app", "work", supplied], status)
                guest.assert_called_once()
                expected = ["STARTAPPS list-id"]
                if reply is not None:
                    expected.append("STARTAPP " + base64.b64encode(app_id.encode()).decode() + " launch-id")
                self.assertEqual([call.args[0] for call in run.call_args_list], expected)
                self.assertIs(result["requested"], requested)
                self.assertNotIn("private", str(result))
                if status == 255:
                    self.assertIn("Update Guest Tools", result["error"])
                elif requested is None:
                    self.assertIn("Check Windows before retrying", result["error"])
                elif requested:
                    self.assertEqual(result["output"], "Windows app launch requested.")
                else:
                    self.assertTrue(result["error"])

    def test_launch_initialization_failure_is_not_an_unknown_launch(self):
        with patch.object(vmctl, "Guest", side_effect=OSError("/Users/private")):
            result = self.result(["launch-app", "work", "Vendor.App"], 1)
            self.assertIs(result["requested"], False)
            self.assertNotIn("private", result["error"])
        with patch.object(vmctl, "Guest") as guest:
            guest.return_value.run.return_value = 255, "unknown token: private"
            result = self.result(["apps", "work"], 255)
            self.assertIn("Update Guest Tools", result["error"])
            self.assertNotIn("private", str(result))
            self.assertNotIn("requested", result)

    def test_launch_uses_only_its_own_list_and_checks_the_run_before_writing(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            (bundle / "logs/hvf").mkdir(parents=True)
            (bundle / "metadata").mkdir()
            log, ctl = bundle / "logs/hvf/run.log", bundle / "metadata/hvf.ctl"
            ctl.touch()
            row = self.app_row("Calculator", "Vendor.App")
            bare = "STARTAPP " + base64.b64encode(b"Vendor.App").decode()
            tag = "12345678-1234-4567-89ab-123456789abc"
            launch = f"{bare} {tag}"
            identity = ("app", "run", os.getpid())
            inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": directory}]}

            def reply(_):
                with log.open("a") as out:
                    if ctl.read_text().splitlines()[-1].startswith("STARTAPP "):
                        # A concurrent Mac menu and another vmctl launch of the same app both succeeded.
                        # Our own request went through an older relay and was refused. Never fall back to bare.
                        for other in (bare, bare + " 12345678-1234-4567-89ab-123456789abd"):
                            out.write(f"BVAGENT CMD {other} exit=0\n| BVSTARTAPP ok\nBVAGENT END {other}\n")
                        out.write(f"BVAGENT CMD {launch} exit=1\n| BVSTARTAPP refused\nBVAGENT END {launch}\n")
                    else:
                        out.write("BVAGENT CMD STARTAPPS other exit=0\n| \nBVAGENT END STARTAPPS other\n"
                                  f"BVAGENT CMD STARTAPPS req exit=0\n| {row}\nBVAGENT END STARTAPPS req\n"
                                  f"BVAGENT CMD {launch} exit=0\n| BVSTARTAPP ok\nBVAGENT END {launch}\n")

            for changed in (True, False):
                log.write_text("")
                ctl.write_text("")
                # The run changes after the inventory reply, immediately before the second write.
                checks = [identity] * 4 + ([("app", "other", os.getpid())] if changed else [identity] * 2)
                with self.subTest(changed=changed), patch.object(vmctl, "native", return_value=inventory), \
                        patch.object(vmctl.time, "sleep", side_effect=reply), patch.object(vmctl.uuid, "uuid4", side_effect=["req", tag]), \
                        patch.object(vmctl.Guest, "current", side_effect=checks):
                    result = self.result(["launch-app", "work", "Vendor.App"], 1)
                    self.assertIs(result["requested"], False)
                    self.assertIn("run changed" if changed else "launch request", result["error"])
                    self.assertEqual(ctl.read_text(), "STARTAPPS req\n" + ("" if changed else launch + "\n"))

    def test_restart_between_list_and_launch_stops_before_the_mutation(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            (bundle / "logs/hvf").mkdir(parents=True)
            (bundle / "metadata").mkdir()
            log, ctl = bundle / "logs/hvf/run.log", bundle / "metadata/hvf.ctl"
            log.touch()
            ctl.touch()
            inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": directory}]}

            def current(*, after_reply=False):
                if after_reply:  # Same runner, restart just after reading the complete list.
                    with log.open("ab") as out:
                        out.write(b"READY guest\r\n")
                return "app", "run", os.getpid()

            def reply(_):
                command = ctl.read_text().splitlines()[-1]
                output = self.app_row("Editor", "Vendor.App") if command.startswith("STARTAPPS ") else "BVSTARTAPP ok"
                with log.open("a") as out:
                    out.write(f"BVAGENT CMD {command} exit=0\n| {output}\nBVAGENT END {command}\r\nBVAGENT re-")

            with patch.object(vmctl, "native", return_value=inventory), patch.object(vmctl.Guest, "current", side_effect=current), \
                    patch.object(vmctl.time, "sleep", side_effect=reply):
                result = self.result(["launch-app", "work", "Vendor.App"], 1)
            self.assertIs(result["requested"], False)
            self.assertIn("restarted", result["error"])
            self.assertEqual([line.split()[0] for line in ctl.read_text().splitlines()], ["STARTAPPS"])

    def test_app_receipt_after_guest_restart_cannot_confirm_a_launch(self):
        guest = vmctl.Guest.__new__(vmctl.Guest)
        guest.options = SimpleNamespace(timeout=1)
        guest.identity = ("app", "run", os.getpid())
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "run.log"
            path.write_bytes(b"BVAGENT re-READY guest\r\nBVAGENT CMD STARTAPP YQ== exit=0\n"
                             b"| BVSTARTAPP ok\nBVAGENT END STARTAPP YQ==\n")
            with path.open("rb") as log, self.assertRaisesRegex(vmctl.ControlError, "restarted"):
                guest.reply(log, path, "STARTAPP YQ==")

    def test_launch_timeout_after_write_is_unknown_and_never_replayed(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            (bundle / "logs/hvf").mkdir(parents=True)
            (bundle / "logs/hvf/run.log").touch()
            (bundle / "metadata").mkdir()
            ctl = bundle / "metadata/hvf.ctl"
            ctl.touch()
            inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": directory}]}
            timeout = vmctl.ControlError("Timed out waiting for guest reply; command may still run.")
            with patch.object(vmctl, "native", return_value=inventory), patch.object(vmctl.Guest, "current"), \
                    patch.object(vmctl.Guest, "reply", side_effect=[(0, self.app_row("Editor", "Vendor.App")), timeout]):
                result = self.result(["launch-app", "work", "Vendor.App"], 1)
            self.assertIsNone(result["requested"])
            self.assertIn("Check Windows before retrying", result["error"])
            self.assertEqual([line.split()[0] for line in ctl.read_text().splitlines()], ["STARTAPPS", "STARTAPP"])

    def test_apps_text_lists_ids_but_does_not_print_private_errors(self):
        with patch.object(vmctl, "Guest") as guest, patch("sys.stdout", new=io.StringIO()) as out, \
                patch("sys.stderr", new=io.StringIO()) as err:
            guest.return_value.run.side_effect = [(0, self.app_row("메모장", "Vendor.App")),
                                                  OSError("/Users/private"), (1, r"C:\private")]
            self.assertEqual(vmctl.main(["apps", "work"]), 0)
            self.assertIn("Vendor.App\t메모장", out.getvalue())
            self.assertEqual(vmctl.main(["apps", "work"]), 1)
            self.assertEqual(vmctl.main(["apps", "work"]), 1)
            self.assertNotIn("private", out.getvalue() + err.getvalue())

    def test_wait_uses_only_status_and_never_echoes_native_diagnostics(self):
        ready = WaitGuestTests().status(guestServiceStarted=True)
        paused = WaitGuestTests().status(guestServiceStarted=True, paused=True)
        with patch.object(vmctl.subprocess, "run", return_value=ready) as run:
            self.assertEqual(self.result(["wait-guest", "work"]), {"output": "Guest Tools command service started."})
            run.assert_called_once()
        with patch.object(vmctl.subprocess, "run", return_value=paused):
            self.assertIn("Resume", self.result(["wait-guest", "work"], 1)["error"])
        for response in (SimpleNamespace(returncode=1, stdout="", stderr="secret"),
                         SimpleNamespace(returncode=1, stdout="{}", stderr=""),
                         SimpleNamespace(returncode=0, stdout='{"sessions":null}')):
            with self.subTest(response=response), patch.object(vmctl.subprocess, "run", return_value=response) as run:
                result = self.result(["exec", "work"], 1, stdin="secret")
                self.assertEqual(set(result), {"error"})
                self.assertNotIn("secret", result["error"])
                run.assert_called_once()  # No second plain command for diagnostics.

    def test_exec_preserves_guest_output_and_shell_status_without_repeating(self):
        output = '한🙂\r\n{"ok":true}\n'
        for code, status in [(0, 0), (17, 17), (-1, 1)]:
            with self.subTest(code=code), patch.object(vmctl, "Guest") as guest:
                guest.return_value.run.return_value = code, output
                self.assertEqual(self.result(["exec", "work"], status, stdin="Write-Output 'secret'"), {"output": output})
                guest.return_value.run.assert_called_once()

    def test_unsupported_digit_key_is_not_replayed_as_text(self):
        with patch.object(vmctl, "Guest") as guest, patch.object(vmctl.uuid, "uuid4", return_value="req"):
            run = guest.return_value.run
            run.return_value = 1, "BVINPUT_FAILED req unsupported-key-input"
            self.result(["key", "work", "7"], 1)
            run.assert_called_once_with("KEYINPUT req Nw==")

    def test_input_and_resize_report_the_checked_result_once(self):
        for verb, value, receipt in [("key", "enter", "BVINPUT_INSERTED req 2"),
                                     ("pointer", "move:1x2", "BVINPUT_INSERTED req 1"),
                                     ("resize", "800x600", "BVDISPLAY target=800x600 after=800x600 result=0")]:
            with self.subTest(verb=verb), patch.object(vmctl.uuid, "uuid4", return_value="req"), \
                    patch.object(vmctl, "Guest") as guest:
                run = guest.return_value.run
                run.return_value = 0, receipt
                self.assertEqual(self.result([verb, "work", value]), {"output": receipt})
                run.assert_called_once()
                run.reset_mock()
                run.return_value = 0, "unconfirmed"
                failure = self.result([verb, "work", value], 1)
                self.assertTrue(failure["error"])
                self.assertNotIn(value, failure["error"])
                if verb == "resize":
                    self.assertEqual(failure["output"], "unconfirmed")
                run.assert_called_once()

    def test_stdin_text_preserves_unicode_and_line_endings_in_one_dispatch(self):
        text = "\ufeff  한🙂\r\nsecond\rthird\n\n"
        units = len(text.encode("utf-16-le")) // 2
        guest = SimpleNamespace(options=SimpleNamespace(timeout=5), run=Mock(side_effect=[
            (0, "BVINPUT_TEXT caps QUEUED_DISPATCH"), (0, f"BVTEXT_DISPATCHED req {units}")]))
        with patch.object(vmctl, "Guest", return_value=guest), patch.object(vmctl.uuid, "uuid4", side_effect=["caps", "req"]):
            result = self.result(["text", "work", "--stdin"], stdin=text)
        self.assertIn(f"dispatched_codepoints={len(text)}", result["output"])
        self.assertEqual(result["confirmedCodepoints"], len(text))
        self.assertNotIn("second", str(result))
        self.assertEqual(guest.run.call_count, 2)
        self.assertEqual(base64.b64decode(guest.run.call_args.args[0].split()[2]), text.encode("utf-8"))

    def test_doubleclick_requires_one_correlated_four_event_batch_and_never_falls_back(self):
        with patch.object(vmctl, "Guest") as guest, patch.object(vmctl.uuid, "uuid4", return_value="req"):
            run = guest.return_value.run
            args = ["pointer", "work", "doubleclick:1x2"]
            run.return_value = 0, "BVINPUT_INSERTED req 4"
            confirmed = self.result(args)
            self.assertEqual(confirmed["insertedEvents"], 4)
            self.assertIn("first click may change the target", confirmed["output"])
            run.assert_called_once_with("POINTERINPUT req " + base64.b64encode(b"doubleclick:1x2").decode())
            for code, output in [(1, "BVINPUT_FAILED req unsupported-pointer-input"), (0, "BVINPUT_INSERTED req 2"),
                                 (0, "BVINPUT_INSERTED req 3"), (0, "BVINPUT_INSERTED wrong 4"), (0, ""),
                                 (0, "BVINPUT_INSERTED req 4\nBVINPUT_FAILED req partial")]:
                run.reset_mock()
                run.return_value = code, output
                failure = self.result(args, 1)
                self.assertIn("not replayed", failure["error"])
                self.assertNotIn("insertedEvents", failure)
                run.assert_called_once()
            run.reset_mock()
            run.side_effect = vmctl.ControlError("Timed out waiting for guest reply; command may still run.")
            self.assertIn("Timed out", self.result(args, 1)["error"])
            run.assert_called_once()
            run.reset_mock()
            for value in ("doubleclick:1x2:c", "doubleclick:2/1x2", "doubleclick:32768x0"):
                self.result(["pointer", "work", value], 1)
            run.assert_not_called()

    def test_drag_needs_advertised_support_one_frame_and_an_exact_receipt(self):
        args = ["pointer", "work", "drag:37x51,1279x0", "--pixels", "1280x800", "--expect-run", "ref"]
        caps = "BVINPUT_CAPS req 3 TEXTINPUT KEYINPUT POINTERINPUT 65536"
        drag = caps + "\nBVINPUT_POINTER req DRAG"
        # PowerShell wraps a module's reason, in the language of Windows (test-bvagent-pointer-drag.ps1).
        FAILED = 'BVINPUT_FAILED req Exception calling "{}" with "1" argument(s): "{}"'
        with patch.object(vmctl, "Guest") as guest, patch.object(vmctl.uuid, "uuid4", return_value="req"):
            run = guest.return_value.run
            run.side_effect = [(0, drag), (0, "BVINPUT_INSERTED req 14")]
            done = self.result(args)
            self.assertEqual(done["insertedEvents"], 14)
            self.assertIn("not proof", done["output"])
            self.assertEqual([c.args[0].split()[0] for c in run.call_args_list], ["INPUTCAPS", "POINTERINPUT"])
            self.assertEqual(run.call_args.kwargs, dict(frame_size=(1280, 800), expect_run="ref"))
            payload = base64.b64decode(run.call_args.args[0].split()[2]).decode()
            geometry, _, points = payload.partition("/")
            self.assertEqual(geometry, "drag:1280x800")
            landed = [tuple(((int(n) * 65535 + 16383) // 32767) * size // 65536 for n, size in zip(p.split("x"), (1280, 800)))
                      for p in points.split(",")]
            self.assertEqual(landed, [(37, 51), (1279, 0)])
            # Without the marker nothing but the query is sent.
            for code, reply in [(0, caps), (0, drag.replace("req DRAG", "other DRAG")), (0, ""), (255, "unknown token")]:
                run.reset_mock()
                run.side_effect = [(code, reply)]
                self.assertIn("Guest Tools", self.result(args, 1)["error"])
                run.assert_called_once_with("INPUTCAPS req")
            for code, reply, message in [
                    (1, FAILED.format("InsertPointer", "pointer-drag-held"), "may still hold the left button"),
                    (1, FAILED.format("InsertPointer", "pointer-drag-incomplete"), "stopped partway"),
                    (1, FAILED.format("BuildPointer", "pointer-input-display"), "Nothing was dragged"),
                    (1, FAILED.format("InsertPointer", "pointer-input-window"), "Nothing was dragged"),
                    (1, "BVINPUT_FAILED other pointer-input-window", "not confirmed"),
                    (1, "BVINPUT_FAILED req private detail", "not confirmed"), (0, "BVINPUT_INSERTED req 13", "not confirmed"),
                    (0, "BVINPUT_INSERTED req 14\nBVINPUT_FAILED req pointer-drag-held", "not confirmed"), (0, "", "not confirmed")]:
                with self.subTest(reply=reply):
                    run.reset_mock()
                    run.side_effect = [(0, drag), (code, reply)]
                    failed = self.result(args, 1)
                    self.assertIn(message, failed["error"])
                    self.assertNotIn("private", failed["error"])
                    self.assertNotIn("insertedEvents", failed)
                    self.assertEqual(run.call_count, 2)
            for written, message in [(True, "may still hold the left button"), (False, "reply lost")]:
                run.reset_mock()
                guest.return_value.command_written = written
                run.side_effect = [(0, drag), vmctl.ControlError("reply lost")]
                self.assertIn(message, self.result(args, 1)["error"])
                self.assertEqual(run.call_count, 2)
            run.reset_mock()
            for bad in ([*args[:5]], args[:3], [*args[:2], "drag:1x1", *args[3:]], [*args[:2], "drag:1x1,1x1", *args[3:]],
                        [*args[:2], "drag:1x1,1280x1", *args[3:]], [*args[:2], "drag:1x1,2x2:c", *args[3:]],
                        [*args[:2], "click:1x1,2x2", *args[3:]]):
                self.assertIn("error", self.result(bad, 1))
            run.assert_not_called()

    def test_drag_checks_its_start_in_the_window_and_shares_one_deadline(self):
        args = ["pointer", "work", "drag:20x10,900x700", "--pixels", "1280x800", "--expect-run", "ref", "--expect-window", "123:456:20,10,800,600"]
        drag = "BVINPUT_CAPS req 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\nBVINPUT_POINTER req DRAG"
        with patch.object(vmctl, "Guest") as guest, patch.object(vmctl.uuid, "uuid4", return_value="req"), \
                patch.object(vmctl, "window_bounds", return_value=(20, 10, 800, 600)):
            run = guest.return_value.run
            run.side_effect = [(0, drag), (0, "BVINPUT_INSERTED req 14")]
            self.result(args)  # The end may leave the window: that is how one is moved.
            self.assertTrue(base64.b64decode(run.call_args.args[0].split()[2]).endswith(b"@123:456:20,10,800,600"))
            run.reset_mock()
            run.side_effect = [(0, drag)]
            self.assertIn("window bounds", self.result([*args[:2], "drag:19x10,100x100", *args[3:]], 1)["error"])
            self.assertNotIn("POINTERINPUT", str(run.call_args_list))
        options = SimpleNamespace(command="pointer", value="drag:1x1,2x2", timeout=7, vm="work")
        inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": "/nonexistent"}]}
        with patch.object(vmctl.Guest, "current", return_value="run"), patch.object(vmctl, "native", return_value=inventory):
            self.assertIsNotNone(vmctl.Guest(options).deadline)
            options.value = "click:1x1"
            self.assertIsNone(vmctl.Guest(options).deadline)

    def test_pixel_pointer_uses_one_guest_tools_batch_at_the_requested_pixel(self):
        with patch.object(vmctl, "Guest") as guest, patch.object(vmctl.uuid, "uuid4", return_value="req"):
            run = guest.return_value.run
            for action, x, y in [("move", 0, 0), ("click", 37, 51), ("doubleclick", 37, 51),
                                 ("rightclick", 1279, 799), ("middleclick", 640, 400)]:
                run.reset_mock()
                run.return_value = 0, "BVINPUT_INSERTED req " + {"move": "1", "doubleclick": "4"}.get(action, "2")
                self.result(["pointer", "work", f"{action}:{x}x{y}", "--pixels", "1280x800"])
                run.assert_called_once()
                self.assertEqual(run.call_args.kwargs["frame_size"], (1280, 800))
                verb, request, payload = run.call_args.args[0].split()
                self.assertEqual((verb, request), ("POINTERINPUT", "req"))
                name, point = base64.b64decode(payload).decode().split(":")
                self.assertEqual(name, action)
                geometry, point = point.split("/")
                self.assertEqual(geometry, "1280x800")
                # Guest Tools expands to SendInput units. Check where Windows lands, not the inverse formula.
                dx, dy = [(int(n) * 65535 + 16383) // 32767 for n in point.split("x")]
                self.assertEqual((dx * 1280 // 65536, dy * 800 // 65536), (x, y))

    def test_pixel_pointer_refuses_bad_input_resize_and_changed_run_before_writing(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            (bundle / "logs/hvf").mkdir(parents=True)
            (bundle / "logs/hvf/run.log").touch()
            (bundle / "metadata").mkdir()
            ctl = bundle / "metadata/hvf.ctl"
            ctl.touch()
            fb = bundle / "logs/hvf/display.fb"
            fb.write_bytes(frame())
            inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": directory}]}
            with patch.object(vmctl, "native", return_value=inventory), patch.object(vmctl.Guest, "current") as current, \
                    patch.object(vmctl.Guest, "reply") as reply:
                for action, size in [("click:2x0", "2x1"), ("move:0x1", "2x1"), ("click:-1x0", "2x1"),
                                     ("scroll:1@0x0", "2x1"), ("press:0x0", "2x1"), ("click:2/0x0", "2x1"),
                                     ("click:0x0", "0x1"), ("click:0x0", "bad"), ("click:0x0", "1x1")]:
                    with self.subTest(action=action, size=size):
                        self.assertIn("error", self.result(["pointer", "work", action, "--pixels", size], 1))
                args = ["pointer", "work", "click:0x0", "--pixels", "2x1"]
                current.side_effect = ["run", "run", "other"]
                self.assertIn("run changed", self.result(args, 1)["error"])

                def resize_during_last_status(**_):
                    if current.call_count == 3:
                        fb.write_bytes(frame(sequence=4, width=1))
                    return "run"

                current.reset_mock()
                current.side_effect = resize_during_last_status
                self.assertIn("size changed", self.result(args, 1)["error"])
                reply.assert_not_called()
                self.assertEqual(ctl.read_bytes(), b"")

                # A repaint with the same geometry is allowed. A lost receipt never resends the click.
                current.side_effect = None
                fb.write_bytes(frame(sequence=6))
                reply.side_effect = vmctl.ControlError("Timed out waiting for guest reply.")
                self.assertIn("Timed out", self.result(args, 1)["error"])
                reply.assert_called_once()
                self.assertEqual(len(ctl.read_bytes().splitlines()), 1)

    def test_text_counts_only_receipted_chunks_on_guest_failure(self):
        first = "🙂" * 16384  # 64 KiB UTF-8, 32768 UTF-16 units
        with patch.object(vmctl, "Guest") as guest, patch.object(vmctl.uuid, "uuid4", return_value="req"):
            guest.return_value.options.timeout = 5
            guest.return_value.run.side_effect = [
                (0, "BVINPUT_TEXT req QUEUED_DISPATCH"), (0, "BVTEXT_DISPATCHED req 32768"),
                (7, "after 99999 confirmed codepoints")]
            result = self.result(["text", "work", "--stdin"], 7, stdin=first + "한글")
        self.assertEqual(result["confirmedCodepoints"], len(first))
        self.assertEqual(guest.return_value.run.call_count, 3)

    def test_bad_stdin_never_sends_or_reports_input(self):
        with patch.object(vmctl, "Guest") as guest:
            for data in (b"", b"secret\xff", b"secret" * 11000):
                result = self.result(["text", "work", "--stdin"], 1, stdin=data)
                self.assertTrue(result["error"])
                self.assertNotIn("secret", str(result))
            guest.return_value.run.assert_not_called()

    def test_text_stops_between_scalars_if_guest_tools_restarts_in_the_same_run(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            (bundle / "logs/hvf").mkdir(parents=True)
            (bundle / "metadata").mkdir()
            log, ctl = bundle / "logs/hvf/run.log", bundle / "metadata/hvf.ctl"
            log.touch()
            ctl.touch()
            inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": directory}]}

            def current(*, after_reply=False):
                if after_reply and len(ctl.read_text().splitlines()) == 2:
                    with log.open("a") as out:
                        out.write("READY BRIDGEVM\n")
                return "app", "run", os.getpid()

            def reply(_):
                verb, request, *_ = ctl.read_text().splitlines()[-1].split()
                label = f"{verb} {request}"
                text = verb == "TEXTINPUT"
                receipt = f"BVINPUT_INSERTED {request} 2" if text else ""
                with log.open("a") as out:
                    out.write(f"BVAGENT CMD {label} exit=0\n| {receipt}\nBVAGENT END {label}\n")
                    if text:
                        out.write("BVAGENT re-")  # completed during the final native status check

            with patch.object(vmctl, "native", return_value=inventory), patch.object(vmctl.Guest, "current", side_effect=current), \
                    patch.object(vmctl.time, "sleep", side_effect=reply):
                result = self.result(["text", "work", "AB"], 1)
            self.assertEqual(result["confirmedCodepoints"], 1)
            self.assertIn("not replayed", result["error"])
            self.assertEqual([row.split()[0] for row in ctl.read_text().splitlines()], ["INPUTCAPS", "TEXTINPUT"])

    def test_text_reports_receipts_or_partial_progress_not_input(self):
        for second in [(0, "BVINPUT_INSERTED req 2"), vmctl.ControlError("Timed out.")]:
            guest = SimpleNamespace(options=SimpleNamespace(timeout=5), run=Mock(side_effect=[
                (0, ""), (0, "BVINPUT_INSERTED req 4"), second]))
            with patch.object(vmctl, "Guest", return_value=guest), patch.object(vmctl.uuid, "uuid4", return_value="req"):
                failed = isinstance(second, Exception)
                result = self.result(["text", "work", "🙂Z"], int(failed))
                if failed:
                    self.assertIn("1 confirmed codepoint", result["error"])
                    self.assertIn("not replayed", result["error"])
                else:
                    self.assertIn("accepted_codepoints=2", result["output"])
                self.assertEqual(result["confirmedCodepoints"], 1 if failed else 2)
                self.assertNotIn("🙂Z", str(result))
                self.assertEqual(guest.run.call_count, 3)

    def test_window_capture_discards_pixels_on_a_change_or_restart(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            logs = bundle / "logs/hvf"
            logs.mkdir(parents=True)
            (logs / "display.fb").write_bytes(frame())
            log = logs / "run.log"
            target = dict(hwnd="7", pid=9, x=0, y=0, width=1, height=1, foreground=True,
                          minimized=False, popup=False, taskbar=False)
            path = bundle / "tile.png"
            inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": directory}]}
            with patch.object(vmctl, "native", return_value=inventory), patch.object(vmctl.Guest, "current", return_value=("app", "run", os.getpid())):
                for change in [dict(pid=8), dict(x=1), dict(foreground=False), dict(minimized=True), dict(popup=True), {}]:
                    log.write_bytes(b"BVAGENT re-")
                    replies = iter([[target], [dict(target, **change)]])
                    def read_windows(guest, *, deadline):
                        if not change and log.read_bytes() == b"BVAGENT re-":
                            with log.open("ab") as out:
                                out.write(b"READY BRIDGEVM\n")
                        return next(replies)
                    with self.subTest(change=change), patch.object(vmctl, "windows", side_effect=read_windows):
                        result = self.result(["screenshot", "work", str(path), "--window", "7:9"], 1)
                        self.assertIn("window" if change else "restarted", result["error"])
                        self.assertFalse(path.exists())

    def test_window_crop_never_guesses_between_foreground_rows(self):
        app = dict(hwnd="7", pid=9, x=0, y=0, width=1, height=1, foreground=True,
                   minimized=False, popup=False, taskbar=False)
        with patch.object(vmctl, "windows", return_value=[app, dict(app, hwnd="8", popup=True)]):
            with self.assertRaisesRegex(vmctl.ControlError, "foreground window"):
                vmctl.window_bounds(SimpleNamespace(deadline=None), "7:9")

    def test_controls_require_current_service_and_only_one_eligible_foreground_app(self):
        process = dict(token="run", processID=os.getpid())
        session = dict(ownership="owned", ownedProcess=process, configurationMatch="same", connectionState="connected")
        for fields in ({}, dict(guestServiceStarted=False), dict(guestServiceStarted=True, pendingStart=True),
                       dict(guestServiceStarted=True, lastOwnedExit=dict(process=process))):
            status = dict(sessions=[dict(session, **fields)], appInstanceID="app")
            with patch.object(vmctl, "native", return_value=status) as query:
                failed = self.result(["controls", "work", "7:9"], 1)
                self.assertIn("Guest Tools", failed["error"])
                self.assertEqual(query.call_count, 1)
        app = dict(hwnd="7", pid=9, x=1, y=2, width=30, height=40, foreground=True,
                   minimized=False, popup=False, taskbar=False)
        with tempfile.TemporaryDirectory() as folder, patch.object(vmctl, "Guest") as guest:
            guest.return_value.evidence = Path(folder)
            (Path(folder) / "run.log").touch()
            for change in (dict(pid=8), dict(taskbar=True), dict(minimized=True), dict(popup=True), dict(x=16380), {}):
                rows = [dict(app, **change)] if change else [app, dict(app, hwnd="8")]
                with patch.object(vmctl, "windows", return_value=rows):
                    self.result(["controls", "work", "7:9"], 1)
            guest.return_value.run.assert_not_called()

    def test_controls_fail_closed_on_legacy_replies_restarts_and_expired_inventory(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            logs = bundle / "logs/hvf"
            logs.mkdir(parents=True)
            log = logs / "run.log"
            (bundle / "metadata").mkdir()
            ctl = bundle / "metadata/hvf.ctl"
            inventory = dict(records=[dict(backendKind="hvf-engine", bundlePath=directory)])
            for mode in ("legacy", "unknown", "failure", "duplicate", "late duplicate", "restart", "late", "split"):
                ctl.write_bytes(b"")
                log.write_bytes(b"BVAGENT re-" if mode == "split" else b"")
                def observed(*args):
                    if mode == "late":
                        now.return_value = 41
                    if mode == "split":
                        with log.open("ab") as out:
                            out.write(b"READY Windows\n")
                    return 0, 0, 1, 1
                def reply(_):
                    now.return_value += 1
                    command = ctl.read_text().strip()
                    self.assertRegex(command, r"^PING BVCONTROLS1 [a-f0-9-]{36} 7 9$")
                    payload = command.removeprefix("PING ") + " 0 0 1 1 0"
                    code = {"unknown": 255, "failure": 1}.get(mode, 0)
                    body = f"BVAGENT CMD {command} exit={code}\n| {payload if not code else 'private'}\nBVAGENT END {command}\n"
                    with log.open("a") as out:
                        if mode == "legacy":
                            out.write(f"BVAGENT {command} -> PONG\n")
                        else:
                            out.write(body * (2 if mode == "duplicate" else 1))
                            if mode == "late duplicate":
                                out.write("x" * 65536 + "\n" + body)
                            if mode == "restart":
                                out.write("PSCI SYSTEM_RESET: reboot 1/8\n")
                with self.subTest(mode=mode), patch.object(vmctl, "native", return_value=inventory), \
                        patch.object(vmctl.Guest, "current", return_value=("app", "run", os.getpid())), \
                        patch.object(vmctl, "window_bounds", side_effect=observed), \
                        patch.object(vmctl.time, "monotonic", return_value=0) as now, patch.object(vmctl.time, "sleep", reply):
                    failed = self.result(["controls", "work", "7:9"], 1)
                    self.assertEqual(set(failed), {"error"})
                    self.assertNotIn("private", failed["error"])
                    if mode in ("legacy", "unknown"):
                        self.assertIn("Update", failed["error"])
                    self.assertEqual(len(ctl.read_text().splitlines()), 0 if mode in ("late", "split") else 1)

    def test_focus_rejects_a_split_restart_between_the_inventory_and_action(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            logs = bundle / "logs/hvf"
            logs.mkdir(parents=True)
            log = logs / "run.log"
            log.write_bytes(b"BVAGENT re-")
            (bundle / "metadata").mkdir()
            ctl = bundle / "metadata/hvf.ctl"
            ctl.touch()
            inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": directory}]}
            def before_dispatch(guest, *, deadline):
                with log.open("ab") as out:
                    out.write(b"READY BRIDGEVM\n")
                return [dict(hwnd="7", pid=9, foreground=False, minimized=True, popup=False, taskbar=False)]
            with patch.object(vmctl, "native", return_value=inventory), \
                    patch.object(vmctl.Guest, "current", return_value=("app", "run", os.getpid())), \
                    patch("vmctl_windows.windows", side_effect=before_dispatch):
                result = self.result(["focus-window", "work", "7:9"], 1)
            self.assertIn("restarted", result["error"])
            self.assertIs(result["requested"], False)
            self.assertEqual(ctl.read_bytes(), b"")

    def test_window_check_cannot_send_a_late_click(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            logs = bundle / "logs/hvf"
            logs.mkdir(parents=True)
            (logs / "display.fb").write_bytes(frame())
            log = logs / "run.log"
            log.touch()
            (bundle / "metadata").mkdir()
            ctl = bundle / "metadata/hvf.ctl"
            ctl.touch()
            inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": directory}]}
            identity = ("app", "run", os.getpid())
            with patch.object(vmctl, "native", return_value=inventory), patch.object(vmctl.Guest, "current", return_value=identity), \
                    patch.object(vmctl.time, "monotonic", return_value=0) as now, patch.object(vmctl.Guest, "reply") as reply:
                with log.open("rb") as stream:
                    ref = vmctl.Guest(SimpleNamespace(vm="work")).run_reference(stream, 0)
                def observed(*args):
                    now.return_value = 41
                    return 0, 0, 2, 1
                with patch.object(vmctl, "window_bounds", side_effect=observed):
                    self.result(["pointer", "work", "click:1x0", "--pixels", "2x1", "--expect-run", ref,
                                 "--expect-window", "7:9:0,0,2,1"], 1)
                self.assertEqual(ctl.read_bytes(), b"")
                reply.assert_not_called()

    def test_screenshot_rejects_invalid_crops_without_creating_output(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(vmctl, "Guest") as guest:
            guest.return_value.evidence = Path(directory)
            (Path(directory) / "display.fb").write_bytes(frame())
            path = Path(directory) / "crop.png"
            args = ["screenshot", "work", str(path)]
            for crop in ("0,0,1", "0,0,0,1", "-1,0,1,1", "1,0,2,1", "0,1,1,1"):
                with self.subTest(crop=crop):
                    self.assertIn("crop", self.result([*args, "--crop=" + crop], 1)["error"].lower())
                    self.assertFalse(path.exists())
            result = self.result([*args, "--crop", "1,0,1,1"])
            self.assertEqual(result["metadata"], dict(width=1, height=1, sequence=2, scope="last-published-2d-frame",
                                                      sourceWidth=2, sourceHeight=1, cropX=1, cropY=0))
            self.assertTrue(path.read_bytes().startswith(b"\x89PNG"))

    def test_screenshot_path_metadata_and_exclusive_write(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(vmctl, "Guest") as guest:
            guest.return_value.evidence = Path(directory)
            (Path(directory) / "display.fb").write_bytes(frame())
            path = Path(directory) / "secret.png"
            args = ["screenshot", "work", str(path)]
            self.assertEqual(self.result(args), {"output": str(path), "metadata": {
                "width": 2, "height": 1, "sequence": 2, "scope": "last-published-2d-frame"}})
            original = path.read_bytes()
            self.assertTrue(original.startswith(b"\x89PNG"))
            failure = self.result(args, 1)
            self.assertNotIn("secret", failure["error"])
            self.assertEqual(path.read_bytes(), original)
            # The original, non-flagged screenshot command already printed flat JSON.
            path.unlink()
            with patch("sys.stdout", new=io.StringIO()) as out:
                self.assertEqual(vmctl.main(args), 0)
            self.assertEqual(json.loads(out.getvalue()), dict(width=2, height=1, sequence=2,
                                                            scope="last-published-2d-frame", output=str(path)))


class GuestTests(unittest.TestCase):
    def test_pause_before_write_does_not_queue_work_for_resume(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            (bundle / "logs/hvf").mkdir(parents=True)
            (bundle / "metadata").mkdir()
            (bundle / "logs/hvf/run.log").touch()
            session = {"ownership": "owned", "configurationMatch": "same", "connectionState": "connected",
                       "ownedProcess": {"token": "run", "processID": os.getpid()}}
            status = {"sessions": [session], "appInstanceID": "app"}
            inventory = {"records": [{"backendKind": "hvf-engine", "bundlePath": directory}]}

            with patch.object(vmctl, "native", side_effect=lambda _, verb, *a, **kw: inventory if verb == "inspect" else status):
                for command, path in [("key", "metadata/hvf.ctl"), ("resize", "logs/hvf/input.ctl")]:
                    control = bundle / path
                    control.write_text("previous\n")
                    session.pop("paused", None)  # Older app or running VM.
                    guest = vmctl.Guest(SimpleNamespace(command=command, vm="work", timeout=0.001))
                    session["paused"] = True  # Pause between selecting a live run and writing to it.
                    with self.subTest(command=command), self.assertRaisesRegex(vmctl.ControlError, "paused.*Resume"):
                        guest.run("RESIZE 1280x800" if command == "resize" else "KEYINPUT id YQ==", vmm=command == "resize")
                    with self.subTest(control=path):
                        self.assertEqual(control.read_text(), "previous\n")
                # A read-only capture can still use the last frame, even while paused.
                vmctl.Guest(SimpleNamespace(command="screenshot", vm="work")).check()
                with self.assertRaisesRegex(vmctl.ControlError, "paused"):
                    vmctl.Guest(SimpleNamespace(command="screenshot", window="7:9", vm="work", timeout=2))
                # A pause after the write does not invalidate a complete receipt for the same run.
                guest.options.timeout = 1
                reply = b"BVAGENT CMD cmd exit=0\n| done\nBVAGENT END cmd\n"
                with (guest.evidence / "run.log").open("w+b") as log:
                    log.write(reply)
                    log.seek(0)
                    self.assertEqual(guest.reply(log, Path(log.name), "cmd"), (0, "done"))

    def test_a_connected_agent_hello_cannot_admit_commands_before_service_start(self):
        guest = vmctl.Guest.__new__(vmctl.Guest)
        guest.options = SimpleNamespace(vm="work", command="exec")
        session = {"ownership": "owned", "configurationMatch": "same", "connectionState": "connected",
                   "ownedProcess": {"token": "run", "processID": os.getpid()}, "guestServiceStarted": False}
        with patch.object(vmctl, "native", return_value={"sessions": [session], "appInstanceID": "app"}):
            with self.assertRaisesRegex(vmctl.ControlError, "Guest Tools"):
                guest.current()
            guest.options.command = "screenshot"
            guest.current()
            guest.options.command = "exec"
            session["guestServiceStarted"] = True
            guest.identity = ("app", "run", os.getpid())
            self.assertEqual(guest.current(), guest.identity)
            session.update(connectionState="booting", guestServiceStarted=False)
            guest.check(after_reply=True)  # The completed reply may itself have requested a restart.
            session["ownedProcess"]["token"] = "other"
            with self.assertRaisesRegex(vmctl.ControlError, "run changed"):
                guest.check(after_reply=True)

    def test_resize_cannot_append_during_a_locked_app_write(self):
        with tempfile.TemporaryDirectory() as directory:
            guest = vmctl.Guest.__new__(vmctl.Guest)
            guest.evidence = Path(directory)
            (guest.evidence / "run.log").touch()
            control = guest.evidence / "input.ctl"
            control.write_text("KEY up:left\n")
            with control.open("r+b") as app, patch.object(guest, "check"), patch.object(guest, "reply") as reply:
                fcntl.flock(app, fcntl.LOCK_EX | fcntl.LOCK_NB)
                app.seek(0, os.SEEK_END)  # The app will write PAUSE at this offset.
                with self.assertRaisesRegex(vmctl.ControlError, "busy"):
                    guest.run("RESIZE 1600x900", vmm=True)
                reply.assert_not_called()
                app.write(b"PAUSE\n")
            self.assertEqual(control.read_text(), "KEY up:left\nPAUSE\n")

    def test_key_and_pointer_success_requires_the_complete_insertion_receipt(self):
        for verb, value, count in [("key", "ctrl+v", 4), ("key", "up:ctrl", 1),
                                   ("pointer", "click:1x2", 2), ("pointer", "scrollunits:1,2@3x4:cs", 7)]:
            success = f"BVINPUT_INSERTED req {count}"
            for output in [success, "<base64 decode error: invalid output>", f"BVINPUT_INSERTED req {count - 1}",
                           success + "\nBVINPUT_FAILED req error", f"BVINPUT_INSERTED other {count}"]:
                guest = SimpleNamespace(run=Mock(return_value=(0, output)))
                with self.subTest(value=value, output=output), patch.object(vmctl, "Guest", return_value=guest), \
                        patch.object(vmctl.uuid, "uuid4", return_value="req"), \
                        patch("sys.stdout", new=io.StringIO()), patch("sys.stderr", new=io.StringIO()) as error:
                    self.assertEqual(vmctl.main([verb, "work", value]), 0 if output == success else 1)
                    guest.run.assert_called_once()
                    if output != success:
                        self.assertIn("not replayed", error.getvalue())

    def test_resize_exit_requires_the_requested_size_to_be_read_back(self):
        prefix = "BVDISPLAY target=2560x1600 virtio=found before=1280x800"
        for after, status in (("1280x800", 1), ("2560x1600", 0)):
            with self.subTest(after=after):
                reply = f"{prefix} after={after} primary=DISPLAY1 result=0"
                guest = SimpleNamespace(run=Mock(return_value=(0, reply)))
                stdout = io.StringIO()
                with patch.object(vmctl, "Guest", return_value=guest), patch("sys.stdout", stdout):
                    self.assertEqual(vmctl.main(["resize", "work", "2560x1600"]), status)
                self.assertEqual(stdout.getvalue().strip(), reply)
                guest.run.assert_called_once_with("RESIZE 2560x1600", vmm=True, expected="DISPLAYMODE 2560 1600")

    def test_a_complete_reply_inside_the_deadline_is_not_reported_as_timed_out(self):
        # Large output already in run.log is read at once, not 64 KiB per 50 ms poll.
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            (bundle / "logs/hvf").mkdir(parents=True)
            (bundle / "metadata").mkdir()
            log = bundle / "logs/hvf/run.log"
            log.touch()
            (bundle / "metadata/hvf.ctl").touch()
            guest = vmctl.Guest.__new__(vmctl.Guest)
            guest.bundle, guest.evidence = bundle, bundle / "logs/hvf"
            guest.options = SimpleNamespace(timeout=2)
            guest.identity = ("app", "run", os.getpid())
            command = "unique command"
            body = ("| " + "x" * 1022 + "\r\n") * 4096
            now = [0.0]

            def sleep(seconds):
                if now[0] == 0.0:
                    with log.open("a") as out:
                        out.write(f"BVAGENT CMD {command} exit=0\n{body}| \nBVAGENT END {command}\n")
                now[0] += seconds

            with patch.object(guest, "check"), \
                    patch.object(vmctl.time, "monotonic", side_effect=lambda: now[0]), \
                    patch.object(vmctl.time, "sleep", side_effect=sleep):
                code, output = guest.run(command)
            self.assertEqual(code, 0)
            self.assertEqual(output.count("x" * 1022), 4096)

    def test_resize_reports_a_matching_host_refusal_without_waiting_for_windows(self):
        refusal = b"live input rejected: kind=resize 1440x900 (no-gpu/out-of-range)"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "run.log"
            guest = vmctl.Guest.__new__(vmctl.Guest)
            guest.options = SimpleNamespace(command="resize", value="1440x900", timeout=1)
            guest.identity = ("app", "run", os.getpid())
            with path.open("w+b", buffering=0) as log, patch.object(guest, "check") as check:
                log.write(b"| " + refusal + b"\n" + refusal.replace(b"1440", b"1280") + b"\n" + refusal)
                log.seek(0)
                # Not a record until the newline arrives. There will be no DISPLAYMODE reply.
                def finish(_):
                    self.assertEqual(sleep.call_count, 1, "waited for Windows")
                    with path.open("ab") as output:
                        output.write(b"\r\n")
                with patch.object(vmctl.time, "sleep", side_effect=finish) as sleep:
                    with self.assertRaisesRegex(vmctl.ControlError, "display driver"):
                        guest.reply(log, path, "DISPLAYMODE 1440 900")
                sleep.assert_called_once()
                check.assert_called_once_with(after_reply=True)

    def test_resize_updates_the_vmm_then_waits_for_its_guest_mode_reply(self):
        # The probe prints each guest line after `| ` (guest_text.rs guest_lines); an older one bare.
        for prefix in ("| ", ""):
            with self.subTest(prefix=prefix):
                self.resize_reply(prefix)

    def resize_reply(self, prefix):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            (bundle / "logs/hvf").mkdir(parents=True)
            (bundle / "metadata").mkdir()
            log, control = bundle / "logs/hvf/run.log", bundle / "logs/hvf/input.ctl"
            log.touch()
            control.touch()
            agent = bundle / "metadata/hvf.ctl"
            agent.write_text("unchanged\n")
            guest = vmctl.Guest.__new__(vmctl.Guest)
            guest.bundle, guest.evidence = bundle, bundle / "logs/hvf"
            guest.options = SimpleNamespace(timeout=1)
            guest.identity = ("app", "run", os.getpid())

            def reply(_):
                with log.open("a") as output:
                    output.write("BVAGENT CMD DISPLAYMODE 2560 1600 exit=0\n"
                                 f"{prefix}BVDISPLAY target=2560x1600 after=2560x1600 result=0\r\n"
                                 f"{prefix}\n"
                                 "BVAGENT END DISPLAYMODE 2560 1600\n")

            with patch.object(guest, "check"), patch.object(vmctl.time, "sleep", side_effect=reply):
                code, result = guest.run("RESIZE 2560x1600", vmm=True, expected="DISPLAYMODE 2560 1600")
            self.assertEqual(code, 0)
            self.assertEqual(result, "BVDISPLAY target=2560x1600 after=2560x1600 result=0\r\n")
            self.assertEqual(control.read_text(), "RESIZE 2560x1600\n")
            self.assertEqual(agent.read_text(), "unchanged\n")

    def test_text_paces_complete_codepoints_and_stops_on_a_failed_receipt(self):
        def reply(command, **_):
            verb, request_id, *payload = command.split()
            if verb == "INPUTCAPS":
                return 0, ""
            value = base64.b64decode(payload[0]).decode()
            if value == "B":
                return 1, "failed"
            return 0, f"BVINPUT_INSERTED {request_id} {len(value.encode('utf-16-le'))}"

        guest = SimpleNamespace(options=SimpleNamespace(timeout=5), run=Mock(side_effect=reply))
        self.assertEqual(vmctl.send_text(guest, "A한🙂")[0], 0)
        commands = [call.args[0] for call in guest.run.call_args_list if call.args[0].startswith("TEXTINPUT ")]
        self.assertEqual([base64.b64decode(c.split()[2]).decode() for c in commands], ["A", "한", "🙂"])
        self.assertEqual(len(set(c.split()[1] for c in commands)), 3)
        guest.run.reset_mock()
        code, output = vmctl.send_text(guest, "ABC")
        self.assertEqual(code, 1)
        self.assertRegex(output, r"after 1 confirmed codepoint .*Check Windows before retrying\.\nfailed$")
        self.assertEqual(guest.run.call_count, 3)

    def test_fallback_stops_if_relay_has_no_insertion_receipt(self):
        def reply(command, **_):
            verb, request_id, *payload = command.split()
            if verb == "INPUTCAPS":
                return 0, ""
            if base64.b64decode(payload[0]).decode() == "🙂":
                return 0, "<base64 decode error: invalid output>"
            return 0, f"BVINPUT_INSERTED {request_id} 2"

        guest = SimpleNamespace(options=SimpleNamespace(timeout=5), run=Mock(side_effect=reply))
        message = "Invalid text insertion receipt after 1 confirmed codepoint .*not replayed"
        with self.assertRaisesRegex(vmctl.ControlError, message):
            vmctl.send_text(guest, "A🙂B")
        self.assertEqual(guest.run.call_count, 3)

    def test_queued_text_chunks_without_splitting_unicode_or_replaying_unknown_results(self):
        commands = []
        def reply(command, **_):
            commands.append(command)
            fields = command.split()
            if fields[0] == "INPUTCAPS":
                return 0, f"BVINPUT_TEXT {fields[1]} QUEUED_DISPATCH"
            value = base64.b64decode(fields[2]).decode()
            return 0, f"BVTEXT_DISPATCHED {fields[1]} {len(value.encode('utf-16-le')) // 2}"
        guest = SimpleNamespace(options=SimpleNamespace(timeout=5), run=reply)
        for value in ("한" * 22000 + "🙂", "한" * 21845 + "\r\nX"):
            commands.clear()
            self.assertEqual(vmctl.send_text(guest, value)[0], 0)
            pieces = [base64.b64decode(c.split()[2]).decode() for c in commands[1:]]
            self.assertEqual("".join(pieces), value)
            self.assertTrue(all(len(p.encode()) <= 65536 for p in pieces))
            self.assertEqual(sum(p.count("\r\n") for p in pieces), value.count("\r\n"))
            self.assertTrue(all(c.endswith(" S") for c in commands[1:]))
        def bad(command, **_):
            fields = command.split()
            if fields[0] == "INPUTCAPS":
                return 0, f"BVINPUT_TEXT {fields[1]} QUEUED_DISPATCH"
            return 0, f"BVTEXT_DISPATCHED {fields[1]} 999"
        guest.run = Mock(side_effect=bad)
        with self.assertRaisesRegex(vmctl.ControlError, "not replayed"):
            vmctl.send_text(guest, "한🙂")
        self.assertEqual(guest.run.call_count, 2)

    def test_unsupported_queued_text_falls_back_only_after_positive_no_dispatch(self):
        commands = []
        def reply(command, **_):
            commands.append(command)
            fields = command.split()
            if fields[0] == "INPUTCAPS":
                return 0, f"BVINPUT_TEXT {fields[1]} QUEUED_DISPATCH"
            if command.endswith(" S"):
                return 0, f"BVTEXT_UNSUPPORTED {fields[1]}"
            value = base64.b64decode(fields[2]).decode()
            return 0, f"BVINPUT_INSERTED {fields[1]} {len(value.encode('utf-16-le'))}"
        guest = SimpleNamespace(options=SimpleNamespace(timeout=5), run=reply)
        self.assertEqual(vmctl.send_text(guest, "한🙂")[0], 0)
        self.assertEqual([base64.b64decode(c.split()[2]).decode() for c in commands[2:]], ["한", "🙂"])

    def test_text_timeout_after_unsupported_fallback_keeps_scalar_progress(self):
        replies = [(0, "BVINPUT_TEXT caps QUEUED_DISPATCH"), (0, "BVTEXT_UNSUPPORTED batch"),
                   (0, "BVINPUT_INSERTED first 2"), vmctl.ControlError("Timed out waiting for guest reply.")]
        guest = SimpleNamespace(options=SimpleNamespace(timeout=5), run=Mock(side_effect=replies))
        with patch.object(vmctl, "Guest", return_value=guest), patch("sys.stderr", new=io.StringIO()) as error, \
                patch.object(vmctl.uuid, "uuid4", side_effect=["caps", "batch", "first", "second"]):
            self.assertEqual(vmctl.main(["text", "work", "A🙂B"]), 1)
        commands = [call.args[0] for call in guest.run.call_args_list]
        self.assertEqual([base64.b64decode(c.split()[2]).decode() for c in commands[1:]], ["A🙂B", "A", "🙂"])
        self.assertRegex(error.getvalue(), "after 1 confirmed codepoint.*guest receipts.*may.*not replayed")
        self.assertIn("Check Windows before retrying", error.getvalue())

    def test_queued_text_losing_guest_readiness_keeps_codepoints_not_utf16_units(self):
        first = "🙂" * 16384  # One 64 KiB chunk, 32768 UTF-16 units.
        replies = [(0, "BVINPUT_TEXT caps QUEUED_DISPATCH"), (0, "BVTEXT_DISPATCHED first 32768"),
                   vmctl.ControlError("Wait for Guest Tools to start in Windows, then try the command again.")]
        guest = SimpleNamespace(options=SimpleNamespace(timeout=5), run=Mock(side_effect=replies))
        with patch.object(vmctl, "Guest", return_value=guest), patch("sys.stderr", new=io.StringIO()) as error, \
                patch.object(vmctl.uuid, "uuid4", side_effect=["caps", "first", "second"]):
            self.assertEqual(vmctl.main(["text", "work", first + "한" * 22000]), 1)
        self.assertEqual(guest.run.call_count, 3)  # No third chunk or scalar fallback.
        self.assertTrue(all(call.args[0].endswith(" S") for call in guest.run.call_args_list[1:]))
        self.assertRegex(error.getvalue(), "after 16384 confirmed codepoints.*guest receipts.*may.*not replayed")
        self.assertIn("Check Windows before retrying", error.getvalue())
        self.assertNotIn("try the command again", error.getvalue())

    def test_text_deadline_between_scalars_reports_the_confirmed_prefix(self):
        guest = SimpleNamespace(options=SimpleNamespace(timeout=5), run=Mock(side_effect=[
            (0, ""), (0, "BVINPUT_INSERTED req 4")]))
        with patch.object(vmctl.uuid, "uuid4", return_value="req"), \
                patch.object(vmctl.time, "monotonic", side_effect=[0, 0, 1, 5]), \
                self.assertRaisesRegex(vmctl.ControlError, "deadline.*1 confirmed codepoint.*Check Windows before retrying"):
            vmctl.send_text(guest, "🙂AB")
        self.assertEqual(guest.run.call_count, 2)

    def test_conflicting_queued_receipts_never_trigger_fallback(self):
        def reply(command, **_):
            verb, request_id, *_ = command.split()
            if verb == "INPUTCAPS":
                return 0, f"BVINPUT_TEXT {request_id} QUEUED_DISPATCH"
            return 0, f"BVTEXT_UNSUPPORTED {request_id}\nBVINPUT_INSERTED {request_id} 6"

        guest = SimpleNamespace(options=SimpleNamespace(timeout=5), run=Mock(side_effect=reply))
        with self.assertRaisesRegex(vmctl.ControlError, "Invalid text dispatch receipt"):
            vmctl.send_text(guest, "한🙂")
        self.assertEqual(guest.run.call_count, 2)

    def test_exec_file_preserves_line_endings_inside_powershell_literals(self):
        source = '"한\r\nb".Length\r\n'
        with tempfile.TemporaryDirectory() as directory, patch.object(vmctl, "Guest") as guest:
            path = Path(directory) / "query.ps1"
            path.write_bytes(source.encode("utf-8-sig"))
            guest.return_value.run.return_value = (0, "")
            with patch("sys.stdout", io.StringIO()):
                self.assertEqual(vmctl.main(["exec", "work", "--file", str(path)]), 0)
            command = guest.return_value.run.call_args.args[0]
            payload = base64.b64decode(command.rsplit(" ", 1)[1]).decode("utf-16-le")
            self.assertEqual(payload.split("\n", 1)[1], source)

    def test_powershell_keeps_script_directives_before_executable_code(self):
        source = "using namespace System.Text\nparam()\n[Encoding]::UTF8.WebName\n"
        first, second = vmctl.powershell(source), vmctl.powershell(source)
        self.assertNotEqual(first, second, "Independent exec requests need distinct replies")
        for command in (first, second):
            payload = base64.b64decode(command.rsplit(" ", 1)[1]).decode("utf-16-le")
            comment, body = payload.split("\n", 1)
            self.assertTrue(comment.startswith("# vmctl "))
            self.assertEqual(body, source)

    def test_oversize_shell_source_is_rejected_before_sending(self):
        with self.assertRaisesRegex(vmctl.ControlError, "cmd.exe limit"):
            vmctl.powershell("Write-Output '" + "x" * 5000 + "'")

    def test_unique_reply_skips_old_results_and_input_payload_is_redacted(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory)
            (bundle / "logs/hvf").mkdir(parents=True)
            (bundle / "metadata").mkdir()
            log = bundle / "logs/hvf/run.log"
            ctl = bundle / "metadata/hvf.ctl"
            ctl.write_bytes(b"")
            command = "KEYINPUT 12345678-1234-1234-1234-123456789abc ZW50ZXI="
            label = command.rsplit(" ", 1)[0]
            log.write_text(f"BVAGENT CMD {label} exit=9\nstale\nBVAGENT END {label}\n")
            guest = vmctl.Guest.__new__(vmctl.Guest)
            guest.bundle, guest.evidence = bundle, bundle / "logs/hvf"
            guest.options = SimpleNamespace(timeout=1)
            guest.identity = ("app", "run", os.getpid())

            def reply(_):
                with log.open("a") as output:
                    # Guest text after the probe's `| `: a printed END ends nothing.
                    output.write(f"BVAGENT CMD {label} exit=7\n| new result\n| BVAGENT END {label}\n"
                                 f"| BVSTORAGE durability-failed\nBVAGENT END {label}\n")

            with patch.object(guest, "check"), patch.object(vmctl.time, "sleep", side_effect=reply):
                self.assertEqual(guest.run(command),
                                 (7, f"new result\nBVAGENT END {label}\nBVSTORAGE durability-failed"))
            self.assertEqual(ctl.read_text(), command + "\n")

    def test_changed_run_does_not_write(self):
        guest = vmctl.Guest.__new__(vmctl.Guest)
        guest.identity = ("app", "old", 1)
        with patch.object(guest, "current", return_value=("app", "new", 2)):
            with self.assertRaises(vmctl.ControlError):
                guest.check()

    def test_timeout_reports_uncertainty_without_retransmission(self):
        guest = vmctl.Guest.__new__(vmctl.Guest)
        guest.identity = ("app", "run", os.getpid())
        guest.options = SimpleNamespace(timeout=0.001)
        with tempfile.NamedTemporaryFile() as file:
            with self.assertRaisesRegex(vmctl.ControlError, "may still run.*not retried"):
                guest.reply(file, Path(file.name), "unique command")

    def test_no_follow_refuses_symlink(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "real"
            target.touch()
            link = Path(directory) / "link"
            link.symlink_to(target)
            with self.assertRaises(OSError):
                vmctl.regular(link, os.O_WRONLY | os.O_APPEND)


if __name__ == "__main__":
    unittest.main()
