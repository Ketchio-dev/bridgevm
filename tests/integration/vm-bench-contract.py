#!/usr/bin/env python3
"""vm_bench.py without a VM: a cancelled campaign, a shutdown that never
completes, a relative --out, and the probe line that times the guest's power-off.

    python3 tests/integration/vm-bench-contract.py
"""

from __future__ import annotations

import base64
import contextlib
import io
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/perf"))
import vm_bench  # noqa: E402

GUEST_OFF = "guest powered off; host teardown follows"
BOOT_ARGS = dict(ready_timeout=600, settle_s=0, idle_s=0, pointer=False, desktop_mode=None, display=False,
                 shutdown_diag=False, stall_idle=False, stall=False, net=False, only=None, skip_suite=True,
                 audio=False, hw_cursor=False, overlap_guard=False, guest_dns_block=False)


def decoded(command):
    return base64.b64decode(command.rsplit(" ", 1)[1]).decode("utf-16-le")


class Clock:
    """time.monotonic, advanced only by time.sleep."""

    def __init__(self):
        self.now = 1000.0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class NeverOff(vm_bench.Engine):
    """A VM that is ready at once and never powers off; `fail` interrupts the boot wait."""

    vmm_pid = None

    def __init__(self, fail=None):
        self.fail = fail
        self.proc = mock.Mock(pid=4242, **{"poll.return_value": None})

    def start(self, boot_dir):
        pass

    def wait_ready(self, deadline):
        if self.fail is not None:
            raise self.fail
        return {"ready_wall_ms": 1}

    def request_shutdown(self):
        pass

    def vmm_alive(self):
        return True

    def stop(self, deadline):
        return False


class CleanShutdown(NeverOff):
    def request_shutdown(self):
        self.proc.returncode = 0

    def vmm_alive(self):
        return self.proc.returncode != 0

    def stop(self, deadline):
        return True


class VmBenchContract(unittest.TestCase):
    def boot(self, engine):
        clock = Clock()
        with mock.patch.object(vm_bench.time, "monotonic", clock.monotonic), \
                mock.patch.object(vm_bench.time, "sleep", clock.sleep), \
                mock.patch.object(vm_bench.os, "killpg") as self.killpg:
            return vm_bench.one_boot(engine, Path("boot-2"), types.SimpleNamespace(**BOOT_ARGS))

    def test_idle_cpu_uses_the_interval_between_samples_not_the_requested_sleep(self):
        engine = CleanShutdown()
        engine.vmm_pid = os.getpid()
        clock = Clock()
        with mock.patch.dict(BOOT_ARGS, idle_s=30), mock.patch.dict(os.environ, BVBENCH_SAMPLE=""), \
                mock.patch.object(vm_bench.time, "monotonic", clock.monotonic), \
                mock.patch.object(vm_bench.time, "sleep", lambda seconds: clock.sleep(36 if seconds == 30 else seconds)), \
                mock.patch.object(vm_bench, "cpu_and_rss", side_effect=[(10.0, 512 * 1024), (13.6, 768 * 1024)]):
            result = vm_bench.one_boot(engine, Path("boot-2"), types.SimpleNamespace(**BOOT_ARGS))
        self.assertTrue(result["clean_exit"])
        self.assertEqual(result["idle_cpu_pct"], 10.0)
        self.assertEqual(result["idle_window_s"], 36.0)
        self.assertEqual(result["rss_mib"], 768)
        if sys.platform == "darwin":
            self.assertGreater(result["footprint_mib"], 0)
        else:
            self.assertNotIn("footprint_mib", result)

    def test_guest_exit_status_controls_which_metrics_reach_the_summary(self):
        engine = CleanShutdown()
        # A command can print a valid metric before a later guest operation fails.
        engine.run = mock.Mock(side_effect=[
            (9, "BVBENCH disk-small-files-flushed 125.0 files/s"),
            (0, "BVBENCH process-spawn 42.0 proc/s"),
        ])
        with mock.patch.dict(BOOT_ARGS, skip_suite=False, only="disk-small-files-flushed,process-spawn"):
            record = self.boot(engine)
        self.assertEqual(record["bench"], {"process-spawn": 42.0})
        self.assertTrue(any("disk-small-files-flushed: exit=9" in error for error in record["errors"]))
        self.assertEqual(record["bench_exit_codes"], {"disk-small-files-flushed": 9, "process-spawn": 0})

        # Older results stored successful multi-metric replies as "no value" errors.
        # Other error output, including from a failing guest command, cannot supply scores.
        record["errors"] += [
            "old: exit=0 no value: BVBENCH recovered 3.0 Hz",
            "old: exit=9 no value: BVBENCH rejected 123.0 Hz",
            "diagnostic failed\nBVBENCH unrelated 1.0 Hz",
        ]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "results.json"
            path.write_text(vm_bench.json.dumps({"identity": {"engine": "mock"}, "boots": [record]}))
            scores = vm_bench.summary(str(path))["median"]
        self.assertEqual(scores["process-spawn"], 42.0)
        self.assertEqual(scores["recovered"], 3.0)
        self.assertNotIn("disk-small-files-flushed", scores)
        self.assertNotIn("rejected", scores)
        self.assertNotIn("unrelated", scores)

    def test_network_throughput_requires_a_complete_hash_verified_download(self):
        def receipt(rate, verified, size):
            return (f"BVBENCH net-download {rate} MiB/s\n"
                    f"BVBENCH net-download-sha256-match {verified} bool\n"
                    f"BVBENCH net-download-mib {size} MiB\n")

        good = dict(boot=1, errors=[], bench={})
        self.assertTrue(vm_bench.record_guest_metrics(good, "net-download", 0, receipt(300, 1, 256)))
        self.assertEqual(good["bench"]["net-download"], 300)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "results.json"
            for verified, size in ((0, 256), (1, 200)):
                with self.subTest(verified=verified, size=size):
                    bad = dict(boot=2, errors=[], bench={})
                    text = receipt(900, verified, size)
                    self.assertFalse(vm_bench.record_guest_metrics(bad, "net-download", 0, text))
                    self.assertNotIn("net-download", bad["bench"])
                    self.assertIn("net-download: payload verification failed", bad["errors"][0])
                    # Existing JSON had no verification at collection time; never aggregate its 900 MiB/s.
                    old = dict(boot=3, errors=[], bench={
                        k: v for k, (v, _) in vm_bench.parse_bvbench(text).items()})
                    path.write_text(vm_bench.json.dumps({"identity": {"engine": "mock"}, "boots": [
                        dict(boot=1, errors=[], bench={}), dict(good, boot=2), old]}))
                    scores = vm_bench.summary(str(path))["samples"]
                    self.assertEqual(scores["net-download"], [300])

    def test_display_rejects_a_sequence_change_during_the_timestamp_read(self):
        clock = Clock()
        unpack = struct.unpack_from
        with tempfile.NamedTemporaryFile() as fb:
            fb.write(struct.pack("<I60x", 0x42564642))
            fb.flush()

            def publish(seq):
                os.pwrite(fb.fileno(), struct.pack("<Q", seq - 1), 24)
                os.pwrite(fb.fileno(), struct.pack("<Q", int(clock.now * 1e9)), 48)
                os.pwrite(fb.fileno(), struct.pack("<Q", seq), 24)

            def read(fmt, view, offset):
                value = unpack(fmt, view, offset)
                if offset == 24 and value == (4,):
                    publish(6)  # the timestamp now belongs to a different even sequence
                return value

            def tick(seconds):
                # Even a rejected sample must request the next frame.
                self.assertEqual(os.pread(fb.fileno(), 8, 32), struct.pack("<Q", int(clock.now * 1e9)))
                clock.sleep(seconds)
                if clock.now == 1000.25:
                    publish(4)
                elif clock.now == 1000.75:
                    publish(8)

            publish(2)  # baseline; the next stable samples are 6 and 8
            with mock.patch.object(vm_bench, "time") as timer, mock.patch.object(struct, "unpack_from", read):
                timer.perf_counter = clock.monotonic
                timer.clock_gettime_ns = lambda _: int(clock.now * 1e9)
                with mock.patch.object(vm_bench, "wait_for_sample", tick):
                    scores = vm_bench.consume_display(Path(fb.name), 1.0, hz=4)
        self.assertEqual(scores, {"display-fps": 2.0, "display-request-ms-p50": 250.0,
                                  "display-request-ms-p95": 250.0, "display-request-ms-max": 250.0,
                                  "display-frame-ms-p50": 500.0,
                                  "display-frame-ms-p95": 500.0, "display-age-ms-p95": 250.0})

    def test_animation_accepts_dpi_blur_only_at_bar_edges(self):
        width, height, stride = 80, 8, 80 * 4
        frame = bytearray(64 + height * stride)
        struct.pack_into("<6IQ", frame, 0, 0x42564642, 1, width, height, stride, 0x34325258, 2)

        def read(pixels):
            row = b"".join(bytes([v]) * 4 for v in [0] * 10 + pixels)
            start = 64 + height // 4 * stride
            frame[start:start + stride] = row.ljust(stride, b"\0")
            return vm_bench.animation_bar(frame, 2)

        # 125% Windows scale: a 30px bar has 28 or 29 pure white pixels.
        core = [255] * 28
        self.assertEqual(read([27, 230] + core + [230, 27]), (width, height, 12))
        self.assertEqual(read([77] + [255] * 29 + [178]), (width, height, 11))
        frame[64 + height // 4 * stride + 10 * 4] = 12  # colored edge, not grayscale
        self.assertIsNone(vm_bench.animation_bar(frame, 2))
        self.assertIsNone(read([27, 0] + core))  # unrelated gray pixel
        self.assertIsNone(read([27, 100, 230] + core))  # too much blur
        self.assertIsNone(read(core + [230, 255]))  # broken white core

    @contextlib.contextmanager
    def animation_source(self):
        clock = Clock()
        width, height, stride = 320, 200, 320 * 4 + 16
        with tempfile.NamedTemporaryFile() as fb:
            fb.write(struct.pack("<6I40x", 0x42564642, 1, width, height, stride, 0x34325258))
            fb.truncate(64 + height * stride)
            fb.flush()

            def publish(seq, x, frame_width=width, age_ms=0):
                os.pwrite(fb.fileno(), struct.pack("<I", frame_width), 8)
                row = bytearray(b"\0\0\0\xff" * width)
                if x is not None:
                    end = min(x + 24, width)
                    row[4 * x:4 * end] = b"\xff\xff\xff\0" * (end - x)
                os.pwrite(fb.fileno(), row, 64 + height // 4 * stride)
                # The stationary software cursor adds two colored pixels at screen center.
                row[width * 2:width * 2 + 8] = b"\x0c\0\0\xff" * 2
                os.pwrite(fb.fileno(), row, 64 + height // 2 * stride)
                stamp = int(clock.now * 1e9) - age_ms * 1_000_000
                os.pwrite(fb.fileno(), struct.pack("<Q", stamp), 48)
                os.pwrite(fb.fileno(), struct.pack("<Q", seq), 24)

            engine = mock.Mock(spec=vm_bench.BridgeVM)
            engine.display_fb = Path(fb.name)
            engine.run.return_value = (0, "BVBENCH guest-render-fps 60.0 fps")

            def sample(frames):
                pending = iter(frames)
                publish(2, 100)  # baseline, possibly old

                def tick(_):
                    clock.sleep(0.125)
                    frame = next(pending, None)
                    if frame:
                        publish(*frame)

                record = {"errors": [], "bench": {}}
                with mock.patch.object(vm_bench, "time") as timer, mock.patch.object(threading, "Timer") as delay:
                    timer.perf_counter = timer.monotonic = clock.monotonic
                    timer.clock_gettime_ns = lambda _: int(clock.now * 1e9)
                    delay.return_value.start.side_effect = lambda: delay.call_args.args[1]()
                    with mock.patch.object(vm_bench, "wait_for_sample", tick):
                        vm_bench.display_test(engine, record)
                return record["bench"]

            yield sample, publish, clock

    def test_animation_distinguishes_bar_motion_from_publications_and_missing_samples(self):
        with self.animation_source() as (sample, publish, _):
            # Three fresh publications at x=0, then a right-clipped bar. Neither the
            # missed publication nor the black row may be bridged as a bar change.
            scores = sample([(4, 0), (6, 0), (8, 0), (10, 315), (14, 20), (16, None), (18, 40)])
            self.assertEqual(scores["display-fps"], round(7 / 6, 1))
            self.assertEqual(scores["display-frame-ms-p95"], 125.0)
            self.assertEqual(scores["display-bar-gap-ms-max"], 375.0)
            self.assertEqual(scores["display-bar-changes"], 1)
            self.assertEqual(scores["display-bar-unreadable"], 1)
            self.assertEqual(scores["display-skipped-publishes"], 1)
            self.assertEqual(scores["display-request-ms-p95"], 125.0)

            still = sample([(4, 10), (6, 10)])
            self.assertEqual(still["display-bar-unreadable"], 0)
            self.assertEqual(still["display-bar-changes"], 0)
            self.assertNotIn("display-bar-gap-ms-max", still)

            absent = sample([(4, None), (6, None)])
            self.assertNotIn("display-bar-hold-ms-max", absent)
            self.assertEqual(absent["display-bar-unreadable"], 2)
            self.assertEqual(absent["display-bar-changes"], 0)
            self.assertNotIn("display-bar-gap-ms-max", absent)

            # A new publication after the timestamp check but during the pixel read
            # invalidates only the bar observation, not the already sampled timestamp.
            unpack = struct.unpack_from

            def race(fmt, view, offset):
                value = unpack(fmt, view, offset)
                if offset == 8 and unpack("<Q", view, 24)[0] == 6:
                    publish(8, 120)
                return value

            with mock.patch.object(struct, "unpack_from", race):
                torn = sample([(4, 30), (6, 60)])
            self.assertEqual(torn["display-fps"], 0.5)
            self.assertEqual(torn["display-bar-unreadable"], 1)
            self.assertEqual(torn["display-bar-changes"], 0)
            self.assertNotIn("display-bar-gap-ms-max", torn)

    def test_animation_hold_uses_only_contiguous_observations_including_repeats(self):
        with self.animation_source() as (sample, publish, clock):
            # A frozen baseline has no new publications, but we see the same
            # readable position on ticks 0 through 47. Don't include its prior age.
            frozen = sample([])
            self.assertEqual(frozen["display-bar-hold-ms-max"], 5875.0)
            self.assertEqual(frozen["display-fps"], 0)
            self.assertEqual(frozen["display-bar-changes"], 0)
            # Position changes at tick 3. Its publication timestamp is 80 ms old.
            still = sample([None, None, (4, 90, 320, 80)])
            self.assertEqual(still["display-bar-hold-ms-max"], 5500.0)
            self.assertEqual(still["display-fps"], round(1 / 6, 1))
            self.assertNotIn("display-bar-gap-ms-max", still)

            # Two observations 125 ms apart; the change is 330 ms after publication.
            moved = sample([(4, 10, 320, 80), (6, 10), (8, 20), (10, None)])
            self.assertEqual(moved["display-bar-hold-ms-max"], 125.0)
            self.assertEqual(moved["display-bar-gap-ms-max"], 330.0)

            # A cut preserves the last observed span, never extending to or across it.
            for cut, after in [((8, 10), 10), ((6, None), 8), ((6, 10, 300), 8)]:
                with self.subTest(cut=cut):
                    run = sample([(4, 10), None, None, cut, (after, 10), (after + 2, None)])
                    self.assertEqual(run["display-bar-hold-ms-max"], 250.0)
                    self.assertNotIn("display-bar-gap-ms-max", run)

            # A busy header isn't a missed publication when the next stable
            # sequence advances by exactly two. The same applies to a torn header.
            busy = sample([(4, 10), (5, 10), (6, 10), (8, None)])
            self.assertEqual(busy["display-bar-hold-ms-max"], 250.0)
            unpack = struct.unpack_from

            def tear_repeat(fmt, view, offset):
                value = unpack(fmt, view, offset)
                if offset == 48 and unpack("<Q", view, 24)[0] == 4 and value[0] < int(clock.now * 1e9):
                    publish(6, 30)
                return value

            with mock.patch.object(struct, "unpack_from", tear_repeat):
                repeated = sample([(4, 30), None, None, (8, None)])
            self.assertEqual(repeated["display-fps"], 0.5)
            self.assertEqual(repeated["display-bar-unreadable"], 1)
            self.assertEqual(repeated["display-bar-hold-ms-max"], 250.0)

    def test_failed_display_workload_does_not_sample_unrelated_host_frames(self):
        # The guest may fail before the three-second delay to start frame sampling.
        engine = mock.Mock(spec=vm_bench.BridgeVM)
        engine.run.return_value = (2, "BVBENCH display-present 60.0 Hz")
        with tempfile.TemporaryDirectory() as tmp:
            engine.display_fb = Path(tmp) / "display.fb"
            engine.display_fb.touch()
            record = {"errors": [], "bench": {}}
            with mock.patch.object(vm_bench, "consume_display") as consume:
                vm_bench.display_test(engine, record)
        consume.assert_not_called()
        self.assertEqual(record["bench"], {})
        self.assertIn("display: exit=2", record["errors"][0])

    def test_resize_ignores_an_unread_boot_time_display_result(self):
        engine = vm_bench.BridgeVM(None, None, None)
        with tempfile.TemporaryDirectory() as tmp:
            engine.log = Path(tmp) / "run.log"
            engine.input_ctl = Path(tmp) / "input.ctl"
            engine.offset, engine.pending = 0, ""
            engine.log.write_text("BVDISPLAY target=1280x800 before=800x600 after=800x600 result=-1\n")
            read_lines = engine._lines

            def lines(deadline):
                self.assertEqual(engine.input_ctl.read_text(), "RESIZE 1280x800\n")
                with engine.log.open("a") as log:
                    log.write("live input accepted: resize=1280x800\n"
                              "| BVDISPLAY target=1280x800 before=800x600 after=1280x800 result=0\n")
                return read_lines(deadline)

            engine._lines = lines
            record = {"errors": []}
            with mock.patch.object(vm_bench.time, "sleep"):
                self.assertTrue(vm_bench.resize_display(engine, record, "1280x800"), record)

    def test_display_scores_require_the_requested_resize_to_apply(self):
        engine = CleanShutdown()
        engine.run = mock.Mock(return_value=(0, "BVBENCH guest-render-fps 60.0 fps"))
        mode = "BVDISPLAY target=1920x1080 before=1280x800 after=1920x1080 result=0"
        scale = "BVDPI target=150 before=100 after=150 result=0"
        for receipt, error in (
            ({"display": mode.replace("after=1920x1080", "after=1280x800")}, "mode not applied"),
            ({"display": mode, "dpi": scale.replace("after=150", "after=100")}, "scale not applied"),
            ({"display": mode, "dpi": scale}, None),
        ):
            with self.subTest(error=error):
                engine.resize = mock.Mock(return_value=receipt)
                engine.run.reset_mock()
                with mock.patch.dict(BOOT_ARGS, display=True, resize="1920x1080@150"):
                    boot = self.boot(engine)
                self.assertTrue(boot["clean_exit"])
                self.assertEqual(boot["resize"], receipt)
                if error is None:
                    engine.run.assert_called_once()
                    self.assertEqual(boot["bench"], {"guest-render-fps": 60.0})
                    self.assertFalse(boot["errors"])
                else:
                    engine.run.assert_not_called()
                    self.assertEqual(boot["bench"], {})
                    self.assertIn(error, boot["errors"][0])

                    # Old receipts scored the display anyway; preserve independent pointer/boot data.
                    boot["bench"] = {"guest-render-fps": 60.0, "display-fps": 60.0, "display-frame-ms-p95": 16.7,
                                     "pointer-display-fps": 30.0}
                    with tempfile.TemporaryDirectory() as tmp:
                        result = Path(tmp) / "results.json"
                        result.write_text(vm_bench.json.dumps({"identity": {"engine": "mock"}, "boots": [boot]}))
                        self.assertEqual(vm_bench.summary(str(result))["median"],
                                         {"ready_wall_ms": 1, "shutdown_ms": 0, "pointer-display-fps": 30.0})

    def test_agent_rtt_requires_the_full_probe_to_succeed(self):
        for replies in ([(0, "bv\r\n")] * 5, [(0, "bv\r\n"), (9, "command failed")]):
            with self.subTest(replies=replies):
                clock = Clock()
                answers = iter(replies)

                def run(command, deadline):
                    if command != "echo bv":
                        return 0, "BVBENCH cursor-hz 120.0 Hz\r\n"
                    clock.sleep(1)
                    return next(answers)

                def inject(points):
                    engine.sent_moves = [(x, y, ns) for (x, y, _), ns in zip(points, (0, 1_000_000, 9_000_000, 41_000_000))]

                engine = types.SimpleNamespace(run=run, inject_moves=inject)
                record = {"bench": {}, "errors": []}
                with mock.patch.object(vm_bench.time, "monotonic", clock.monotonic):
                    vm_bench.pointer_test(engine, record)
                self.assertEqual(record["bench"].pop("pointer-send-ms-p95"), 32)
                self.assertEqual(record["bench"].pop("pointer-send-ms-p50"), 8)
                self.assertEqual(record["bench"].pop("pointer-send-ms-max"), 32)
                if len(replies) == 5:
                    self.assertEqual(record["errors"], [])
                    self.assertEqual(record["bench"], {"cursor-hz": 120.0, "agent-cmd-hz": 1.0,
                                                       "agent-rtt-p50": 1000.0, "agent-rtt-p95": 1000.0})
                else:
                    self.assertEqual(record["errors"], ["agent rtt: exit=9 command failed"])
                    self.assertEqual(record["bench"], {"cursor-hz": 120.0})

    def test_comparison_does_not_rank_display_mode_dimensions_as_performance(self):
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            for engine, width, fps, latency in (("bridgevm", 1280, 60.0, 12.0), ("qemu", 1920, 50.0, 22.0)):
                path = Path(tmp) / f"{engine}.json"
                boot = dict(boot=1, errors=[], bench={"desktop-width": width, "display-fps": fps,
                                                    "pointer-cursor-lag-ms-p95": latency})
                path.write_text(vm_bench.json.dumps({"identity": {"engine": engine}, "boots": [boot]}))
                paths.append(str(path))
            printed = io.StringIO()
            with contextlib.redirect_stdout(printed):
                vm_bench.compare(*paths)
        rows = {line.split()[0]: line.split()[1:] for line in printed.getvalue().splitlines() if line}
        self.assertEqual(rows["desktop-width"], ["1280.0", "1920.0"])
        self.assertEqual(rows["display-fps"][:3], ["60.0", "50.0", "bridgevm"])
        self.assertEqual(rows["pointer-cursor-lag-ms-p95"][:3], ["12.0", "22.0", "bridgevm"])

    def test_mixed_timers_show_motion_samples_without_picking_a_winner(self):
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            for engine, hz in (("bridgevm", 44), ("qemu", 100)):
                path = Path(tmp) / f"{engine}.json"
                identity = {"engine": engine}
                if engine == "qemu":
                    identity["sample_timer"] = "kqueue"
                boot = dict(boot=1, errors=[], ready_wall_ms=8000,
                            bench={"display-fps": hz, "cursor-hz": hz, "pointer-cursor-lag-ms-p95": 5})
                path.write_text(vm_bench.json.dumps({"identity": identity, "boots": [boot]}))
                paths.append(str(path))
            printed = io.StringIO()
            with contextlib.redirect_stdout(printed):
                vm_bench.compare(*paths)
        rows = {line.split()[0]: line.split()[1:] for line in printed.getvalue().splitlines() if line}
        self.assertEqual(rows["cursor-hz"], ["44.0", "100.0"])
        self.assertEqual(rows["display-fps"], ["44.0", "100.0"])
        self.assertEqual(rows["pointer-cursor-lag-ms-p95"], ["5.0", "5.0"])
        self.assertEqual(rows["ready_wall_ms"][2], "tie")

    def test_pointer_injection_failure_does_not_supply_cursor_scores(self):
        clock = Clock()
        def run(command, deadline):
            if command != "echo bv":
                return 0, "BVBENCH cursor-hz 0.0 Hz"
            clock.sleep(1)
            return 0, "bv"

        engine = types.SimpleNamespace(run=run, inject_moves=mock.Mock(side_effect=BrokenPipeError("input closed")))
        record = {"bench": {}, "errors": []}
        with mock.patch.object(vm_bench.time, "monotonic", clock.monotonic), \
                mock.patch.object(threading, "excepthook") as unreported:
            vm_bench.pointer_test(engine, record)
        self.assertNotIn("cursor-hz", record["bench"])
        self.assertEqual(record["bench"]["agent-cmd-hz"], 1.0)
        self.assertEqual(record["errors"], ["pointer injection: BrokenPipeError: input closed"])
        unreported.assert_not_called()

    def test_historical_partial_agent_rtt_is_left_out_of_comparison(self):
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            for engine, rtt, errors in (("bridgevm", 10.0, ["agent rtt: exit=9 command failed"]),
                                        ("qemu", 100.0, [])):
                path = Path(tmp) / f"{engine}.json"
                bench = {"cursor-hz": 120.0, "agent-cmd-hz": 0.2 if errors else 10.0,
                         "agent-rtt-p50": rtt, "agent-rtt-p95": rtt}
                boot = dict(boot=2, clean_exit=True, errors=errors, bench=bench)
                path.write_text(vm_bench.json.dumps({"identity": {"engine": engine}, "boots": [boot]}))
                paths.append(str(path))
            printed = io.StringIO()
            with contextlib.redirect_stdout(printed):
                vm_bench.compare(*paths)
            samples = vm_bench.summary(paths[0])["samples"]
        self.assertEqual(samples, {"cursor-hz": [120.0]})
        row = next(line for line in printed.getvalue().splitlines() if line.startswith("agent-rtt-p95"))
        self.assertEqual(row.split(), ["agent-rtt-p95", "None", "100.0"])

    def test_shutdown_request_failure_keeps_raw_metrics_but_never_scores_the_boot(self):
        engine = CleanShutdown()
        engine.run = mock.Mock(return_value=(0, "BVBENCH process-spawn 400.0 proc/s"))
        engine.request_shutdown = mock.Mock(side_effect=BrokenPipeError("control channel closed"))
        engine.proc.wait.return_value = -signal.SIGKILL
        with mock.patch.dict(BOOT_ARGS, skip_suite=False, only="process-spawn"):
            record = self.boot(engine)
        self.assertEqual(record["bench"], {"process-spawn": 400.0})
        self.killpg.assert_called_once_with(4242, signal.SIGKILL)
        self.assertEqual(record["process_status"], -signal.SIGKILL)
        self.assertEqual(record["invalid"], "boot: BrokenPipeError: control channel closed")
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "results.json"
            historical = dict(record)
            del historical["invalid"]  # older harness still wrote the raw boot error and scores
            valid = dict(boot=3, errors=[], bench={"process-spawn": 42.0})
            path.write_text(vm_bench.json.dumps({"identity": {"engine": "mock"}, "boots": [historical, valid]}))
            result = vm_bench.summary(str(path))
        self.assertEqual(result["samples"], {"process-spawn": [42.0]})
        self.assertEqual(result["invalid"], ["boot 2: boot: BrokenPipeError: control channel closed"])

    def test_a_shutdown_that_never_completes_is_an_error_and_no_shutdown_sample(self):
        record = self.boot(NeverOff())
        self.assertNotIn("shutdown_ms", record)
        self.assertEqual(record["errors"], ["shutdown: the VMM still ran 240 s after the request"])
        self.assertFalse(record["clean_exit"])
        self.assertIn("still ran 240 s", record["invalid"])

    def test_unconfirmed_shutdowns_cannot_supply_scores_even_in_old_results(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "results.json"
            legacy = dict(boot=2, errors=[], bench={"process-spawn": 42.0})
            timeout = dict(legacy, boot=3, clean_exit=False, ready_wall_ms=1,
                           bench={"process-spawn": 400.0},
                           errors=["shutdown: the VMM still ran 240 s after the request"])
            path.write_text(vm_bench.json.dumps({"identity": {"engine": "mock"}, "boots": [legacy, timeout]}))
            result = vm_bench.summary(str(path))
        self.assertEqual(result["samples"], {"process-spawn": [42.0]})
        self.assertEqual(result["invalid"], ["boot 3: shutdown: the VMM still ran 240 s after the request"])

    def test_a_failed_start_does_not_inherit_the_previous_boot_exit(self):
        engine = CleanShutdown()
        engine.proc = mock.Mock(returncode=0, **{"poll.return_value": 0})
        engine.start = mock.Mock(side_effect=OSError("no runner"))
        result = self.boot(engine)
        self.assertEqual(result["invalid"], "boot: OSError: no runner")
        self.assertNotIn("process_status", result)

    def test_a_runner_that_fails_during_shutdown_does_not_supply_scores(self):
        class Runner(vm_bench.Engine):
            vmm_pid = None

            def request_shutdown(self):
                self.proc.stdin.close()

        for status in (0, 7):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as tmp, subprocess.Popen(
                [sys.executable, "-c", f"import sys; sys.stdin.read(); sys.exit({status})"],
                stdin=subprocess.PIPE,
            ) as proc:
                engine = Runner()
                engine.proc = proc
                record = dict(boot=1, errors=[], bench={"process-spawn": 42.0})
                vm_bench.shutdown_boot(engine, record)
                self.assertEqual(record["process_status"], status)
                self.assertEqual(record["clean_exit"], status == 0)
                self.assertEqual("shutdown_ms" in record, status == 0)
                if status != 0:
                    self.assertIn("shutdown: VMM exited with status 7", record["errors"])
                path = Path(tmp) / "results.json"
                path.write_text(vm_bench.json.dumps({"identity": {"engine": "mock"}, "boots": [record]}))
                scores = vm_bench.summary(str(path))["median"]
                self.assertEqual("process-spawn" in scores, status == 0)

    def test_the_overlap_guard_marks_a_boot_whose_process_outlives_its_window_invalid(self):
        engine = NeverOff()
        answers = iter(["BVGUARD pids=7", "BVGUARD pids=7,9"])  # after READY, then as the idle window opens
        engine.run = lambda command, deadline: (0, next(answers))
        with mock.patch.dict(BOOT_ARGS, overlap_guard=True):
            record = self.boot(engine)
        self.assertEqual(record["invalid"], "a bench process was still running when idle opened")
        self.assertIn("overlap guard before idle: processes [9] still running", record["errors"])

    def test_qemu_timeout_cannot_feed_a_late_reply_to_the_next_workload(self):
        engine = CleanShutdown()
        qemu = vm_bench.Qemu(None, None, None)
        qemu.wire = vm_bench.AgentWire.__new__(vm_bench.AgentWire)
        qemu.wire.buf = b""
        host, guest = socket.socketpair()
        with host, guest:
            qemu.wire.sock = host
            commands = []

            def run(command, deadline):
                commands.append(command)
                if len(commands) != 1:
                    return qemu.run("echo display", deadline)
                try:
                    return qemu.run("echo desktop", 0)  # the first workload reached its reply deadline
                finally:
                    reply = base64.b64encode(b"BVBENCH desktop-width 1280 px")
                    guest.sendall(b"OUT 0 " + reply + b"\n")  # arrives after the deadline

            engine.run = run
            with mock.patch.dict(BOOT_ARGS, desktop_mode="native", display=True, resize=None):
                boot = self.boot(engine)
        self.assertTrue(boot["clean_exit"])
        self.assertEqual(len(commands), 1, f"unexpected later results: {boot['bench']}")
        self.assertEqual(boot["bench"], {})
        self.assertIn("QEMU agent reply was lost", boot["invalid"])

    def test_old_qemu_reply_timeout_cannot_supply_scores(self):
        def old_receipt(engine):
            return {"identity": {"engine": engine}, "boots": [
                dict(boot=1, errors=[], bench={}),
                dict(boot=2, clean_exit=True, errors=["desktop-mode: TimeoutError: no reply for: echo desktop"],
                     bench={"desktop-width": 1280}),
                dict(boot=3, clean_exit=True, errors=[], bench={"desktop-width": 1920}),
            ]}

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "results.json"
            for engine, expected in (("qemu", [1920]), ("bridgevm", [1280, 1920])):
                with self.subTest(engine=engine):
                    path.write_text(vm_bench.json.dumps(old_receipt(engine)))
                    scores = vm_bench.summary(str(path))
                    self.assertEqual(scores["samples"]["desktop-width"], expected)
                    self.assertEqual(len(scores["invalid"]), int(engine == "qemu"))

    def test_a_guard_with_no_answer_ends_the_boot_invalid_through_its_shutdown(self):
        # A late guard reply would stay in QEMU's agent stream and become the next command's output.
        for answers, window in (([TimeoutError("guard")], "the settle window"),
                                (["BVGUARD pids=7", TimeoutError("guard")], "idle")):
            with self.subTest(window=window):
                engine, replies, sent = NeverOff(), iter(answers), []
                engine.request_shutdown = mock.Mock()

                def run(command, deadline):
                    sent.append(command)
                    reply = next(replies)
                    if isinstance(reply, Exception):
                        raise reply
                    return 0, reply
                engine.run = run
                with mock.patch.dict(BOOT_ARGS, overlap_guard=True, skip_suite=False, only="process-spawn"):
                    record = self.boot(engine)
                self.assertEqual(len(sent), len(answers), "a guest command followed the unanswered guard")
                engine.request_shutdown.assert_called_once()
                self.assertEqual(record["invalid"], f"the overlap guard gave no answer before {window}")
                self.assertEqual(record["errors"][0], f"overlap guard before {window}: no answer")
                self.assertNotIn("boot: ", " ".join(record["errors"]))

    def test_failed_guest_guard_commands_cannot_admit_a_boot(self):
        cases = (
            (dict(overlap_guard=True), "BVGUARD pids=", "overlap guard"),
            (dict(guest_dns_block=True), "BVDNS adapters=1 5/2=127.0.0.1 5/23=::1", "guest DNS block"),
        )
        for options, marker, guard in cases:
            with self.subTest(guard=guard), mock.patch.dict(BOOT_ARGS, **options):
                engine = CleanShutdown()
                engine.run = mock.Mock(return_value=(7, marker + "\ncommand failed"))
                record = self.boot(engine)
                self.assertTrue(record["clean_exit"])
                self.assertIn(guard, record.get("invalid", ""))
                self.assertTrue(any("exit=7" in error for error in record["errors"]))
                engine.run.assert_called_once()

    def test_the_guest_dns_block_marks_a_boot_whose_guest_keeps_a_dns_server_invalid(self):
        net = "BVNET rx=10 tx=5"
        for dns, invalid in (("BVDNS adapters=1 5/2=127.0.0.1 5/23=::1", None),
                             ("BVDNS adapters=1 5/2=127.0.0.1 5/23=fec0:0:0:ffff::1", "the guest DNS block did not apply")):
            with self.subTest(dns=dns), mock.patch.dict(BOOT_ARGS, guest_dns_block=True):
                engine = CleanShutdown()
                engine.run = lambda command, deadline, dns=dns: (0, dns if "BVDNS" in decoded(command) else net)
                record = self.boot(engine)
                self.assertEqual(record.get("invalid"), invalid)
                self.assertEqual(record["guest_net_bytes"], {w: {"rx": 10, "tx": 5} for w in ("ready", "before", "after")})
        self.assertEqual(vm_bench.nat_stats(b"x\nvirtio-net NAT stats: guest_frames=7 dns_queries=0\n"),
                         {"guest_frames": "7", "dns_queries": "0"})

    def test_a_dns_block_with_no_answer_ends_the_boot_invalid_through_its_shutdown(self):
        engine, sent = NeverOff(), []
        engine.request_shutdown = mock.Mock()

        def run(command, deadline):
            sent.append(command)
            raise TimeoutError("dns")
        engine.run = run
        with mock.patch.dict(BOOT_ARGS, guest_dns_block=True, skip_suite=False, only="process-spawn"):
            record = self.boot(engine)
        self.assertEqual(len(sent), 1, "a guest command followed the unanswered DNS block")
        engine.request_shutdown.assert_called_once()
        self.assertEqual(record["invalid"], "the guest DNS block gave no answer")
        self.assertNotIn("boot: ", " ".join(record["errors"]))

    def test_interrupted_multi_boot_campaign_does_not_score_its_warmup(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            out = Path(tmp) / "run"
            args = types.SimpleNamespace(engine="qemu", out=out, disk="d", vars="v", boots=2, net=False, keep_media=False)
            warmup = {"boot": 1, "clean_exit": True, "errors": [], "bench": {}, "ready_wall_ms": 1000}
            with mock.patch.object(vm_bench, "identity", return_value={"engine": "qemu"}), \
                    mock.patch.object(vm_bench, "clone"), mock.patch.object(vm_bench.shutil, "copyfile"), \
                    mock.patch.object(vm_bench, "one_boot", side_effect=[warmup, KeyboardInterrupt()]), \
                    self.assertRaises(KeyboardInterrupt):
                vm_bench.run(args)
            path = out / "results.json"
            result = vm_bench.summary(str(path))
            self.assertEqual(result["samples"], {})
            raw = vm_bench.json.loads(path.read_text())
            self.assertEqual(raw["boots"], [warmup])
            # Single-boot campaigns score their one boot. Older receipts lack the new count.
            for planned in (1, None):
                if planned is None:
                    raw.pop("planned_boots", None)
                else:
                    raw["planned_boots"] = planned
                path.write_text(vm_bench.json.dumps(raw))
                self.assertEqual(vm_bench.summary(str(path))["samples"]["ready_wall_ms"], [1000])

    def test_a_guard_invalid_boot_is_left_out_of_the_comparison_and_named(self):
        def results(boots):
            path = Path(self.tmp.name) / f"r{len(os.listdir(self.tmp.name))}.json"
            path.write_text(vm_bench.json.dumps({"identity": {"engine": "bridgevm"}, "boots": boots}))
            return str(path)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        boot = lambda n, cpu, **extra: dict(boot=n, errors=[], bench={}, idle_cpu_pct=cpu, **extra)  # noqa: E731
        mixed = vm_bench.summary(results([boot(1, 1.0), boot(2, 99.0, invalid="a bench process was still running "
                                                                "when idle opened"), boot(3, 5.0)]))
        self.assertEqual(mixed["median"]["idle_cpu_pct"], 5.0)
        self.assertEqual(mixed["invalid"], ["boot 2: a bench process was still running when idle opened"])
        only_invalid = results([boot(1, 1.0), boot(2, 99.0, invalid="x")])
        self.assertEqual(vm_bench.summary(only_invalid)["median"], {})
        printed = io.StringIO()
        with contextlib.redirect_stdout(printed):
            vm_bench.compare(only_invalid, results([boot(1, 1.0), boot(2, 4.0)]))
        self.assertIn("bridgevm: left out, boot 2: x", printed.getvalue())
        self.assertIn("bridgevm: no valid measured boot", printed.getvalue())
        self.assertNotIn("99.0", printed.getvalue())

    def test_sigterm_or_ctrl_c_during_a_boot_kills_the_vm_and_ends_the_campaign(self):
        for error in (SystemExit(143), KeyboardInterrupt()):
            with self.subTest(error=type(error).__name__), self.assertRaises(type(error)):
                self.boot(NeverOff(fail=error))
            self.killpg.assert_called_once_with(4242, signal.SIGKILL)

    def test_a_relative_out_reaches_the_runner_as_absolute_paths(self):
        launched = {}

        def one_boot(engine, boot_dir, _args):
            with mock.patch.object(vm_bench.subprocess, "Popen") as popen:
                engine.start(boot_dir)
            launched.update(popen.call_args.kwargs, cmd=popen.call_args.args[0])
            return {"boot": 1}

        args = types.SimpleNamespace(engine="bridgevm", out="campaign", probe="probe", disk="disk.raw",
                                     vars="vars.fd", boots=1, net=False, keep_media=False, cpus=4, ram_mib=6144,
                                     no_xhci=False, display=False, audio=False,
                                     guest_date="2026-08-01T00:00:00", bvm_env=[])
        caller = os.getcwd()
        with tempfile.TemporaryDirectory() as scratch, contextlib.redirect_stdout(io.StringIO()):
            os.chdir(scratch)
            try:
                Path("probe").write_bytes(b"probe")
                with mock.patch.object(vm_bench, "identity", return_value={}), \
                        mock.patch.object(vm_bench, "clone"), \
                        mock.patch.object(vm_bench.subprocess, "run"), \
                        mock.patch.object(vm_bench, "one_boot", one_boot):
                    vm_bench.run(args)
            finally:
                os.chdir(caller)
        self.assertEqual(launched["cwd"], vm_bench.ROOT)
        self.assertTrue(launched["stdout"].closed, "only the runner should keep its stdout descriptor")
        cmd = launched["cmd"]
        paths = [cmd[cmd.index(flag) + 1] for flag in ("--target", "--vars", "--evidence-dir",
                                                       "--agent-service-control", "--input-control")]
        for path in paths + [launched["env"]["BRIDGEVM_PREBUILT_PROBE"]]:
            self.assertTrue(Path(path).is_absolute(), path)

    def test_bench_runner_uses_the_staged_probe_and_date_in_its_receipt(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            root = Path(tmp)
            original = root / "probe"
            original.write_bytes(b"chosen probe")
            other = root / "other"
            other.write_bytes(b"different probe")
            out = root / "run"
            args = types.SimpleNamespace(engine="bridgevm", out=out, probe=original, disk=root / "disk",
                                         vars=root / "vars", boots=1, net=False, keep_media=False,
                                         cpus=4, ram_mib=6144, no_xhci=False,
                                         display=False, audio=False, guest_date="2026-08-01T00:00:00",
                                         bvm_env=[f"BRIDGEVM_PREBUILT_PROBE={other}", "BRIDGEVM_GUEST_RTC_EPOCH=0",
                                                  "BRIDGEVM_NVME_UNLOCKED_IO=1"])

            def launch(engine, boot_dir, _args):
                engine.start(boot_dir)
                return {"boot": 1}

            with mock.patch.object(vm_bench, "identity", return_value={"engine": "bridgevm"}), \
                    mock.patch.object(vm_bench, "clone"), mock.patch.object(vm_bench.subprocess, "run"), \
                    mock.patch.object(vm_bench, "one_boot", side_effect=launch), \
                    mock.patch.object(vm_bench.subprocess, "Popen") as popen:
                vm_bench.run(args)
            env = popen.call_args.kwargs["env"]
            receipt = vm_bench.json.loads((out / "results.json").read_text())
            launched = Path(env["BRIDGEVM_PREBUILT_PROBE"])
            self.assertEqual(vm_bench.hashlib.sha256(launched.read_bytes()).hexdigest(),
                             receipt["identity"]["probe_sha256"])
            self.assertEqual(launched, out.resolve() / "bin/hvf_gic_boot_probe")
            self.assertEqual(env["BRIDGEVM_GUEST_RTC_EPOCH"], "1785542400")
            self.assertEqual(env["BRIDGEVM_NVME_UNLOCKED_IO"], "1")

    def test_interrupted_receipt_write_keeps_the_previous_boot_readable(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            out = Path(tmp) / "run"
            args = types.SimpleNamespace(engine="qemu", out=out, disk="d", vars="v", boots=2, net=False, keep_media=False)
            receipt = out / "results.json"
            write_text = Path.write_text

            def write(path, text, *other, **kwargs):
                if '"boot": 2' in text:
                    write_text(path, text[:12], *other, **kwargs)
                    raise OSError("synthetic interrupted receipt write")
                return write_text(path, text, *other, **kwargs)

            with mock.patch.object(vm_bench, "identity", return_value={"engine": "qemu"}), \
                    mock.patch.object(vm_bench, "clone"), mock.patch.object(vm_bench.shutil, "copyfile"), \
                    mock.patch.object(vm_bench, "one_boot", side_effect=[{"boot": 1}, {"boot": 2}]), \
                    mock.patch.object(Path, "write_text", write), \
                    self.assertRaisesRegex(OSError, "interrupted receipt write"):
                vm_bench.run(args)
            self.assertEqual(vm_bench.json.loads(receipt.read_text())["boots"], [{"boot": 1}])
            self.assertEqual({path.name for path in out.iterdir()}, {"boot-1", "boot-2", "results.json"})

    def test_a_packaged_probe_runs_from_a_private_copy_of_its_bundle(self):
        with tempfile.TemporaryDirectory() as scratch, contextlib.redirect_stdout(io.StringIO()):
            root = Path(scratch).resolve()
            app = root / "BridgeVM.app"
            probe_path = Path("Contents/Resources/target/release/examples/hvf_gic_boot_probe")
            library_path = Path("Contents/Frameworks/libvirglrenderer.1.dylib")
            probe = app / probe_path
            probe.parent.mkdir(parents=True)
            probe.write_bytes(b"signed probe")
            (app / "Contents/Info.plist").write_text("example app")
            (app / library_path).parent.mkdir()
            (app / library_path).write_bytes(b"signed library")
            out = root / "run"
            staged_app = out / "bin/BridgeVM.app"
            args = types.SimpleNamespace(engine="bridgevm", out=out, probe=probe, disk=root / "disk.raw",
                                         vars=root / "vars.fd", boots=1, net=False, keep_media=False)

            def copy_bundle(command, **_):
                self.assertEqual(command, ["/usr/bin/ditto", str(app), str(staged_app)])
                shutil.copytree(command[1], command[2], symlinks=True)

            with mock.patch.object(vm_bench, "identity", return_value={}), \
                    mock.patch.object(vm_bench, "clone"), \
                    mock.patch.object(vm_bench.subprocess, "run", side_effect=copy_bundle) as copy_command, \
                    mock.patch.object(vm_bench, "one_boot", return_value={"boot": 1}):
                vm_bench.run(args)
            copy_command.assert_called_once()
            self.assertEqual(Path(args.probe), staged_app / probe_path)
            self.assertEqual(Path(args.probe).read_bytes(), probe.read_bytes())
            self.assertEqual((staged_app / library_path).read_bytes(), (app / library_path).read_bytes())
            self.assertEqual((out / "bin").stat().st_mode & 0o777, 0o700)

    def test_an_unknown_only_test_stops_before_any_vm_starts(self):
        argv = ["vm_bench.py", "run", "--engine", "qemu", "--disk", "d", "--vars", "v", "--out", "o",
                "--only", "cpu-sha256-mt,mem-first-tuch"]
        with mock.patch.object(sys, "argv", argv), mock.patch.object(vm_bench, "run") as run, \
                contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            vm_bench.main()
        run.assert_not_called()
        argv[-1] = "cpu-sha256-1t,cpu-sha256-mt,mem-first-touch,mem-copy"
        with mock.patch.object(sys, "argv", argv), mock.patch.object(vm_bench, "run") as run, \
                mock.patch.object(vm_bench.signal, "signal"):
            vm_bench.main()
        self.assertEqual(run.call_args.args[0].only, argv[-1])

    def test_empty_campaigns_fail_before_clone_or_boot(self):
        base = ["vm_bench.py", "run", "--engine", "qemu", "--disk", "d", "--vars", "v", "--out", "o"]
        for flags, message in ((["--boots", "0"], "--boots must be at least 1"),
                               (["--only", "net-download"], "net-download requires --net"),
                               (["--only", ","], "--only must name a workload"),
                               (["--skip-suite", "--only", "process-spawn"], "--only cannot be used with --skip-suite")):
            with self.subTest(flags=flags), mock.patch.object(sys, "argv", base + flags), \
                    mock.patch.object(vm_bench, "run") as run, mock.patch.object(vm_bench.signal, "signal"), \
                    contextlib.redirect_stderr(io.StringIO()) as err:
                with self.assertRaises(SystemExit) as status:
                    vm_bench.main()
                self.assertEqual(status.exception.code, 2)
                self.assertIn(message, err.getvalue())
                run.assert_not_called()
        with mock.patch.object(sys, "argv", base + ["--boots", "1", "--net", "--only", "net-download"]), \
                mock.patch.object(vm_bench, "run") as run, mock.patch.object(vm_bench.signal, "signal"):
            vm_bench.main()
        self.assertEqual(run.call_args.args[0].only, "net-download")

    def test_guest_off_is_seen_on_the_probes_power_off_line(self):
        with tempfile.TemporaryDirectory() as scratch:
            engine = vm_bench.BridgeVM(None, Path("disk.raw"), Path("vars.fd"))
            engine.log, engine.offset, engine.pending = Path(scratch) / "run.log", 0, ""
            engine.proc = mock.Mock(**{"poll.return_value": None})
            engine.log.write_text(f"BVAGENT SERVICE alive t=1\n{GUEST_OFF}\n")
            self.assertTrue(engine.guest_off_seen())

    def test_guest_lines_read_without_the_probes_prefix_and_a_printed_end_ends_nothing(self):
        with tempfile.TemporaryDirectory() as scratch:
            engine = vm_bench.BridgeVM(None, Path("disk.raw"), Path("vars.fd"))
            engine.log, engine.offset, engine.pending = Path(scratch) / "run.log", 0, ""
            engine.ctl, engine.input_ctl = Path(scratch) / "agent.ctl", Path(scratch) / "input.ctl"
            engine.proc = mock.Mock(**{"poll.return_value": None})
            engine.log.write_text("BVAGENT CMD probe exit=0\n| BVBENCH x 1 MB/s\r\n| BVAGENT END probe\n| \nBVAGENT END probe\n")
            deadline = vm_bench.time.monotonic() + 5
            self.assertEqual(engine.run("probe", deadline), (0, "BVBENCH x 1 MB/s\r\nBVAGENT END probe\n"))
            read_lines = engine._lines

            def lines(deadline):
                with engine.log.open("a") as log:
                    log.write("BVAGENT CMD DISPLAYMODE 1920 1080 exit=0\n| BVDISPLAY target=1920x1080 result=0\r\n| \n"
                              "BVAGENT END DISPLAYMODE 1920 1080\n")
                return read_lines(deadline)

            engine._lines = lines
            self.assertEqual(engine.resize("1920x1080", deadline), {"display": "BVDISPLAY target=1920x1080 result=0"})


if __name__ == "__main__":
    unittest.main()
