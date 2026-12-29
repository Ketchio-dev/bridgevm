#!/usr/bin/env python3
"""Boot one Windows disk clone under BridgeVM or QEMU/HVF and measure it.

  vm_bench.py run --engine bridgevm|qemu --disk RAW --vars FD --out DIR
                  [--boots 2] [--cpus 4] [--ram-mib 6144] [--net] [--probe BIN]
  vm_bench.py compare A/results.json B/results.json

Every boot reuses one APFS clone of the disk and vars (canonical media are never
opened for writing); boot 1 is a warm-up that settles first-boot device setup.
Per boot: wall time from VMM launch to the resident agent's handshake, the
VMM's idle host CPU, RSS and physical footprint, then the shared in-guest suite. Results are live
single runs (evidence rank 2) on a shared host, never a criterion pass.
"""

from __future__ import annotations

import argparse
import base64
import calendar
import ctypes
import hashlib
import mmap
import struct
import math
import http.server
import json
import os
import platform
import re
import select
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import textwrap
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from agent_wire import AgentWire  # noqa: E402
from guest_bench_commands import (  # noqa: E402
    GUEST_DNS_BLOCK, GUEST_NET_BYTES, HIGHER_IS_BETTER, OVERLAP_GUARD, SUITE, audio_loop, command_line, cursor_logger, desktop_mode, display_animation,
    net_download, parse_bvbench,
    stall_under_flush, stall_idle)

ROOT = Path(__file__).resolve().parents[2]
QEMU_FIRMWARE = "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"
QEMU_VARS_TEMPLATE = "/opt/homebrew/share/qemu/edk2-arm-vars.fd"
SHUTDOWN = "shutdown.exe /p /f"
# The probe prints this at PSCI SYSTEM_OFF, before it persists media and reports the stop.
GUEST_OFF = "guest powered off; host teardown follows"
SHUTDOWN_TIMEOUT_S = 240
# The app's command that switches viogpudo's hardware cursor on (from the next Windows start).
APP_HW_CURSOR = ROOT / "apps/macos/Sources/BridgeVMControl/HvfEngine/HvfDisplayDriverHardwareCursor.swift"


def guest_line(line: str) -> str:
    """A line of guest output as the guest printed it: the probe prints each after `| ` (guest_text.rs
    guest_lines), so none can end a reply or pass for a host record; an older probe prints it bare."""
    return line[2:] if line.startswith("| ") else line


def clone(src: Path, dst: Path) -> None:
    libc = ctypes.CDLL("libc.dylib", use_errno=True)
    if libc.clonefile(os.fsencode(str(src)), os.fsencode(str(dst)), 0) != 0:
        raise OSError(ctypes.get_errno(), f"clonefile needs one APFS volume: {dst}")
    os.chmod(dst, 0o600)  # the staged source is read-only; its clone is the writable lane copy


def cpu_and_rss(pid: int) -> tuple[float, int] | None:
    fields = subprocess.run(["ps", "-o", "time=,rss=", "-p", str(pid)], capture_output=True, text=True).stdout.split()
    if len(fields) != 2:
        return None
    clock, days = fields[0], 0
    if "-" in clock:
        day, clock = clock.split("-")
        days = int(day)
    seconds = 0.0
    for part in clock.split(":"):
        seconds = seconds * 60 + float(part)
    return days * 86400 + seconds, int(fields[1])


def footprint_mib(pid: int) -> int | None:
    """macOS's memory charge for the VMM. RSS can exceed guest RAM by several GiB."""
    if sys.platform != "darwin":
        return None

    # sys/resource.h, RUSAGE_INFO_V0. Keep the whole result, including both timestamps.
    class Usage(ctypes.Structure):
        _fields_ = [("uuid", ctypes.c_ubyte * 16), ("user_time", ctypes.c_uint64),
                    ("system_time", ctypes.c_uint64), ("pkg_idle_wkups", ctypes.c_uint64),
                    ("interrupt_wkups", ctypes.c_uint64), ("pageins", ctypes.c_uint64),
                    ("wired_size", ctypes.c_uint64), ("resident_size", ctypes.c_uint64),
                    ("phys_footprint", ctypes.c_uint64), ("proc_start_abstime", ctypes.c_uint64),
                    ("proc_exit_abstime", ctypes.c_uint64)]

    usage = Usage()
    if ctypes.CDLL("libproc.dylib").proc_pid_rusage(pid, 0, ctypes.byref(usage)) != 0:
        return None
    return round(usage.phys_footprint / (1 << 20))


def descendant(root_pid: int, needle: str) -> int | None:
    rows = subprocess.run(["ps", "-Ao", "pid=,ppid=,args="], capture_output=True, text=True).stdout.splitlines()
    parent, args = {}, {}
    for row in rows:
        pid, ppid, cmd = (row.split(None, 2) + [""])[:3]
        parent[int(pid)], args[int(pid)] = int(ppid), cmd
    for pid, cmd in args.items():
        hop = pid
        while needle in cmd.split(" ")[0] and hop in parent and hop > 1:
            hop = parent[hop]
            if hop == root_pid:
                return pid
    return None


class Engine:
    proc: subprocess.Popen
    vmm_pid: int | None
    sent_moves: list[tuple[int, int, int]]

    def vmm_alive(self) -> bool:
        if self.vmm_pid is None or self.vmm_pid == self.proc.pid:
            return self.proc.poll() is None
        try:
            os.kill(self.vmm_pid, 0)
            return True
        except ProcessLookupError:
            return False

    def stop(self, deadline: float) -> bool:
        """True if the process exited without the deadline kill."""
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                return True
            time.sleep(0.5)
        os.killpg(self.proc.pid, signal.SIGKILL)
        self.proc.wait()
        return False


class QemuReplyLost(Exception):
    """The next QEMU RUN could consume the reply to an earlier command."""


class Qemu(Engine):
    def __init__(self, args, disk: Path, vars_fd: Path):
        self.args, self.disk, self.vars_fd = args, disk, vars_fd

    def start(self, boot_dir: Path) -> None:
        sock = f"/tmp/bvbench-{os.getpid()}-{boot_dir.name}.sock"
        self.qmp_path = sock + ".qmp"
        cmd = [
            "qemu-system-aarch64", "-name", "bvbench", "-machine", "virt,highmem=on,gic-version=3",
            "-accel", "hvf", "-cpu", "host", "-smp", str(self.args.cpus), "-m", str(self.args.ram_mib),
            "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={QEMU_FIRMWARE}",
            "-drive", f"if=pflash,format=raw,unit=1,file={self.vars_fd}",
            "-drive", f"if=none,id=disk0,format=raw,file={self.disk},discard=unmap,detect-zeroes=unmap",
            "-device", "nvme,drive=disk0,serial=bvbench0,bootindex=0", "-device", "ramfb",
            "-device", "qemu-xhci,id=xhci", "-device", "usb-kbd,bus=xhci.0", "-device", "usb-tablet,bus=xhci.0",
            "-device", "virtio-serial-pci,id=vser",
            "-chardev", f"socket,id=agent,path={sock},server=on,wait=off",
            "-device", "virtserialport,bus=vser.0,chardev=agent,name=org.bridgevm.agent.0",
            "-display", "none", "-monitor", "none", "-serial", f"file:{boot_dir / 'serial.log'}",
            "-rtc", f"base={self.args.guest_date}", "-qmp", f"unix:{sock}.qmp,server=on,wait=off",
        ] + (["-nic", "user,model=virtio-net-pci"] if self.args.net else ["-nic", "none"]) + [
            arg.replace("{boot}", str(boot_dir)) for arg in self.args.qemu_arg]
        log = open(boot_dir / "qemu.log", "w")
        self.t0 = time.monotonic()
        self.proc = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        self.vmm_pid = self.proc.pid
        self.wire = AgentWire(sock, self.t0 + 60)

    def wait_ready(self, deadline: float) -> dict:
        self.wire.wait_ready(deadline)
        return {"ready_wall_ms": round((time.monotonic() - self.t0) * 1000)}

    def run(self, command: str, deadline: float) -> tuple[int, str]:
        try:
            return self.wire.run(command, deadline)
        except OSError as error:  # includes timeout and disconnect; OUT carries no request ID
            raise QemuReplyLost(f"QEMU agent reply was lost: {error}") from error

    def request_shutdown(self) -> None:
        self.wire.send("RUN " + base64.b64encode(SHUTDOWN.encode()).decode())

    def inject_moves(self, points) -> None:
        """usb-tablet absolute moves through QMP input-send-event at the given pace."""
        qmp = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        qmp.connect(self.qmp_path)
        reader = qmp.makefile("rb")
        reader.readline()
        qmp.sendall(b'{"execute":"qmp_capabilities"}\n')
        reader.readline()
        threading.Thread(target=lambda: [None for _ in iter(reader.readline, b"")], daemon=True).start()
        for x, y, due in points:
            wait_for_sample(due - time.monotonic())
            event = {"execute": "input-send-event", "arguments": {"events": [
                {"type": "abs", "data": {"axis": "x", "value": x}},
                {"type": "abs", "data": {"axis": "y", "value": y}}]}}
            qmp.sendall(json.dumps(event).encode() + b"\n")
            self.sent_moves.append((x, y, time.monotonic_ns()))
        qmp.close()


class BridgeVM(Engine):
    def __init__(self, args, disk: Path, vars_fd: Path):
        self.args, self.disk, self.vars_fd = args, disk, vars_fd

    def start(self, boot_dir: Path) -> None:
        self.ctl = boot_dir / "ctl.txt"
        self.ctl.write_text("")
        self.input_ctl = boot_dir / "input.ctl"
        self.input_ctl.write_text("")
        evidence = boot_dir / "hvf"
        self.log, self.offset, self.pending = evidence / "run.log", 0, ""
        cmd = [
            "bash", str(ROOT / "scripts/run-hvf-windows-installed-boot.sh"), "--target", str(self.disk),
            "--vars", str(self.vars_fd), "--evidence-dir", str(evidence), "--release", "--skip-build",
            "--smp-cpus", str(self.args.cpus), "--ram-mib", str(self.args.ram_mib),
            "--agent-service-control", str(self.ctl),
            "--watchdog-ms", "3600000",
        ] + (["--virtio-net"] if self.args.net else []) + (
            [] if self.args.no_xhci else ["--enable-xhci", "--input-control", str(self.input_ctl)])
        self.display_fb = evidence / "display.fb"
        self.display_cursor = evidence / "display.cursor"  # the device's hardware cursor, beside display.fb
        if self.args.display:  # the app's export settings (HvfEngineConfig): frames on request, 33 ms fallback
            cmd += ["--display-export-ms", "100", "--ramfb-display-export-ms", "33",
                    "--display-export-fb", str(self.display_fb)]
        epoch = calendar.timegm(time.strptime(self.args.guest_date, "%Y-%m-%dT%H:%M:%S"))
        env = dict(os.environ)
        if self.args.audio:  # the HDA device without a host sink: silent on the host
            env["BRIDGEVM_HDA"] = "1"
        env.update(item.split("=", 1) for item in self.args.bvm_env)
        # The receipt identifies the staged binary and configured guest date, not caller overrides.
        env.update(BRIDGEVM_PREBUILT_PROBE=str(self.args.probe), BRIDGEVM_GUEST_RTC_EPOCH=str(epoch))
        with open(boot_dir / "runner.log", "w") as runner_log:
            self.t0 = time.monotonic()
            self.proc = subprocess.Popen(cmd, cwd=ROOT, env=env, stdout=runner_log, stderr=subprocess.STDOUT,
                                         start_new_session=True)
        self.vmm_pid = None

    def _lines(self, deadline: float, poll: float = 0.25):
        while time.monotonic() < deadline:
            if self.log.exists():
                with open(self.log, "rb") as handle:
                    handle.seek(self.offset)
                    data = handle.read()
                self.offset += len(data)
                self.pending += data.decode("utf-8", "replace")
                *done, self.pending = self.pending.split("\n")
                yield from done
            if self.proc.poll() is not None:
                raise RuntimeError(f"BridgeVM runner exited {self.proc.returncode}")
            time.sleep(poll)
        raise TimeoutError("BridgeVM deadline")

    def wait_ready(self, deadline: float) -> dict:
        result = {}
        for line in self._lines(deadline):
            if line.startswith("BVAGENT READY ") and "ready_wall_ms" not in result:
                result["ready_wall_ms"] = round((time.monotonic() - self.t0) * 1000)
                result["boot_timer_desktop_ms"] = int(line.rsplit(" t=", 1)[1].split()[0])  # since the VM started
            if line.startswith("BVAGENT SERVICE start"):
                self.vmm_pid = descendant(self.proc.pid, "hvf_gic_boot_probe")
                return result
        return result

    def run(self, command: str, deadline: float) -> tuple[int, str]:
        with open(self.ctl, "a") as handle:
            handle.write(command + "\n")
        # The runner logs input commands without their payload (VERB <uuid>).
        label = " ".join(command.split(" ")[:2]) if command.split(" ")[0].endswith("INPUT") else command
        head, body, code = f"BVAGENT CMD {label} exit=", None, 0
        # Reply latency is measured and QEMU's socket is immediate: poll the log
        # at 0.5 ms so the harness adds ~0.25 ms on average, not ~1 ms.
        for line in self._lines(deadline, poll=0.0005):
            if body is None and line.startswith(head):
                body, code = [], int(line[len(head):])
            elif body is not None and line == f"BVAGENT END {label}":
                return code, "\n".join(body)
            elif body is not None:
                body.append(guest_line(line))
        raise TimeoutError(command[:60])

    def request_shutdown(self) -> None:
        with open(self.ctl, "a") as handle:
            handle.write(SHUTDOWN + "\n")

    def inject_moves(self, points) -> None:
        """xHCI tablet moves through the live input control file (the legacy route)."""
        with open(self.input_ctl, "a") as handle:
            for x, y, due in points:
                wait_for_sample(due - time.monotonic())
                handle.write(f"POINTER move:{x}x{y}\n")
                handle.flush()
                self.sent_moves.append((x, y, time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)))

    def resize(self, request: str, deadline: float) -> dict:
        """Ask for a guest display mode as the app does when its window changes size (`RESIZE WxH[@P]` in the
        live input file, like verify-a8-window-resize.sh) and wait for the agent's BVDISPLAY line, and with @P its
        BVDPI line, reporting it."""
        mode, _, scale = request.partition("@")
        # An unread boot-time desktop switch can have the same target. Start at
        # the end of the current log, not at the previous command's read cursor.
        self.offset, self.pending = self.log.stat().st_size, ""
        with open(self.input_ctl, "a") as handle:
            handle.write(f"RESIZE {request}\n")
        seen = {}
        for line in map(guest_line, self._lines(deadline)):
            if "display" not in seen and line.startswith(f"BVDISPLAY target={mode} "):
                seen["display"] = line.strip()
            elif "display" in seen and scale and line.startswith("BVDPI "):
                seen["dpi"] = line.strip()
            if "display" in seen and ("dpi" in seen or not scale):
                return seen
        return seen

    def guest_off_seen(self) -> bool:
        """PSCI SYSTEM_OFF reached the VMM; the rest of shutdown_ms is host teardown."""
        try:
            for line in self._lines(time.monotonic() + 0.3):
                if line == GUEST_OFF:
                    return True
        except (TimeoutError, RuntimeError):
            pass
        return False


class _Blob(http.server.BaseHTTPRequestHandler):
    payload = os.urandom(1 << 20) * 256

    def do_GET(self):  # noqa: N802
        self.send_response(200)
        self.send_header("Content-Length", str(len(self.payload)))
        self.end_headers()
        self.wfile.write(self.payload)

    def log_message(self, *_):
        pass


def blob_server() -> str:
    """Serve 256 MiB on the host's LAN address, which both NATs reach as an external host."""
    probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    probe.connect(("192.0.2.1", 9))
    address = probe.getsockname()[0]
    probe.close()
    server = http.server.ThreadingHTTPServer((address, 0), _Blob)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://{address}:{server.server_address[1]}/blob"


def circle(count: int, hz: float, start: float):
    return [(16384 + int(8000 * math.cos(i / 20)), 16384 + int(8000 * math.sin(i / 20)), start + i / hz)
            for i in range(count)]


def verified_download(values: dict[str, float]) -> bool:
    return (values.get("net-download-sha256-match") == 1
            and values.get("net-download-mib") == len(_Blob.payload) / (1 << 20))


def record_guest_metrics(record: dict, name: str, code: int, text: str) -> bool:
    """A completed guest command contributes its metric lines only when it succeeded."""
    record.setdefault("bench_exit_codes", {})[name] = code
    if code:
        record["errors"].append(f"{name}: exit={code}: {text.strip()[:300]}")
        return False
    values = {metric: value for metric, (value, _) in parse_bvbench(text).items()}
    if not values:
        record["errors"].append(f"{name}: exit=0 no value: {text.strip()[:300]}")
        return False
    if name == "net-download" and ("net-download" not in values or not verified_download(values)):
        record["errors"].append(f"{name}: payload verification failed: {text.strip()[:300]}")
        return False
    record["bench"].update(values)
    return True


_sample_clock = threading.local()


def wait_for_sample(seconds: float) -> None:
    """A timer per sampler thread. Background time.sleep bunched 120 Hz writes up to 74 ms apart."""
    if seconds <= 0:
        return
    if sys.platform != "darwin":
        return time.sleep(seconds)
    if not hasattr(_sample_clock, "timer"):
        _sample_clock.timer = select.kqueue()
    # sys/event.h NOTE_NSECONDS | NOTE_CRITICAL: request minimal timer coalescing.
    event = select.kevent(1, filter=select.KQ_FILTER_TIMER, flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                          fflags=0x04 | 0x20, data=max(1, int(seconds * 1e9)))
    _sample_clock.timer.control([event], 1)


def host_intervals(name: str, ns: list[int]) -> dict:
    """Actual host sampling or injection cadence. A late timer can bunch 120 Hz requests."""
    gaps = sorted((b - a) / 1e6 for a, b in zip(ns, ns[1:]))
    if not gaps:
        return {}
    return {f"{name}-ms-p50": round(gaps[len(gaps) // 2], 1),
            f"{name}-ms-p95": round(gaps[int(len(gaps) * 0.95)], 1),
            f"{name}-ms-max": round(gaps[-1], 1)}


def pointer_test(engine: Engine, record: dict) -> None:
    """Device route: 120 Hz absolute moves for 5 s while a guest logger counts cursor changes.
    Agent route: sequential trivial RUN round trips for 5 s (one command in flight, like the app's
    ordered input queue, which waits for each receipt)."""
    injection_error = None

    def inject():
        nonlocal injection_error
        try:
            engine.inject_moves(points)
        except OSError as error:
            injection_error = error

    engine.sent_moves = []
    points = circle(600, 120.0, time.monotonic() + 1.5)
    injector = threading.Thread(target=inject)
    injector.start()
    seen = {}  # with --display: frames reaching the host while only the cursor moves (60 Hz consumer)
    watcher = cursor_watcher = None
    states = []  # with the guest's hardware cursor: what display.cursor published meanwhile
    if isinstance(engine, BridgeVM) and engine.display_fb.exists():
        watcher = threading.Timer(2.5, lambda: seen.update(consume_display(engine.display_fb, 3.0, hz=60.0)))
        watcher.start()
        if engine.display_cursor.exists():
            cursor_watcher = threading.Timer(2.5, lambda: states.extend(watch_cursor(engine.display_cursor, 3.0)))
            cursor_watcher.start()
    code, text = engine.run(command_line(cursor_logger(8000)), time.monotonic() + 120)
    injector.join()
    for timer in (watcher, cursor_watcher):
        if timer is not None:
            timer.join()  # a Timer's join waits for its function too
    if injection_error is not None:
        record["errors"].append(f"pointer injection: {type(injection_error).__name__}: {injection_error}")
    elif record_guest_metrics(record, "pointer", code, text):
        record["bench"].update(host_intervals("pointer-send", [ns for _, _, ns in engine.sent_moves]))
        record["bench"].update({"pointer-" + k: v for k, v in seen.items()})
        if states:
            with open(engine.display_fb, "rb") as handle:  # the guest frame's size, for the moves' pixels
                width, height = struct.unpack_from("<2I", handle.read(16), 8)
            record["bench"].update(cursor_metrics(states, engine.sent_moves, width, height))
    rtts, stop = [], time.monotonic() + 5
    echo = "echo bv"  # both engines wrap a plain command line into RUN
    while time.monotonic() < stop:
        started = time.monotonic()
        code, text = engine.run(echo, time.monotonic() + 30)
        if code != 0 or "bv" not in text:
            record["errors"].append(f"agent rtt: exit={code} {text.strip()[:120]}")
            return  # a partial window cannot supply RTT or command-rate scores
        rtts.append((time.monotonic() - started) * 1000)
    if rtts:
        rtts.sort()
        record["bench"].update({"agent-cmd-hz": round(len(rtts) / 5, 1),
                                "agent-rtt-p50": round(rtts[len(rtts) // 2], 1),
                                "agent-rtt-p95": round(rtts[int(len(rtts) * 0.95)], 1)})


def watch_cursor(path: Path, seconds: float) -> list[tuple[int, int, int]]:
    """Read display.cursor at about 1 kHz like the app's display tick (even sequence at byte 24): each
    new visible position of the guest's pointer (the sprite's top left plus the hot spot) with its
    publish time (CLOCK_UPTIME_RAW ns at byte 48)."""
    fd = os.open(path, os.O_RDONLY)
    try:
        view = mmap.mmap(fd, 64, mmap.MAP_SHARED, mmap.PROT_READ)
        states, last_seq, last_pos = [], None, None
        stop = time.perf_counter() + seconds
        while time.perf_counter() < stop and struct.unpack_from("<I", view, 0)[0] == 0x42564352:
            seq = struct.unpack_from("<Q", view, 24)[0]
            if seq % 2 == 0 and seq != last_seq:
                _, flags, x, y, published, hot_x, hot_y = struct.unpack_from("<IIiiQII", view, 32)
                if struct.unpack_from("<Q", view, 24)[0] == seq:  # not torn by a publish meanwhile
                    last_seq = seq
                    if flags & 1 and (x + hot_x, y + hot_y) != last_pos:
                        last_pos = (x + hot_x, y + hot_y)
                        states.append((published, *last_pos))
            wait_for_sample(0.001)
        view.close()
    finally:
        os.close(fd)
    return states


def cursor_metrics(states, sent, width: int, height: int) -> dict:
    """Hardware cursor moves reaching the host while the pointer moves, and each one's lag: from writing
    the move to input.ctl to the device publishing it. A position belongs to the latest sent move within
    4 guest pixels of it in the last 0.5 s (one circle step is about 15 pixels at 1280x800; a lap
    takes about 1 s)."""
    out = {}
    if len(states) >= 3:
        span = (states[-1][0] - states[0][0]) / 1e9
        gaps = sorted((b[0] - a[0]) / 1e6 for a, b in zip(states, states[1:]))
        out.update({"pointer-cursor-hz": round((len(states) - 1) / span, 1) if span > 0 else 0.0,
                    "pointer-cursor-gap-ms-p50": round(gaps[len(gaps) // 2], 1),
                    "pointer-cursor-gap-ms-p95": round(gaps[int(len(gaps) * 0.95)], 1)})
    lags, sent = [], list(sent)
    for published, x, y in states:
        for sx, sy, ns in reversed(sent):
            if ns > published or published - ns > 500e6:
                continue
            if math.hypot(sx * width / 32767 - x, sy * height / 32767 - y) <= 4:
                lags.append((published - ns) / 1e6)
                break
    if lags:
        lags.sort()
        out.update({"pointer-cursor-lag-ms-p50": round(lags[len(lags) // 2], 1),
                    "pointer-cursor-lag-ms-p95": round(lags[int(len(lags) * 0.95)], 1),
                    "pointer-cursor-matched-pct": round(100 * len(lags) / len(states), 1)})
    return out


def hw_cursor_command() -> str:
    """The app's own command, from its one raw multi-line string, so the bench switches the cursor on
    exactly as the app does (the app puts the value to write, `$want`, in front of it)."""
    script = APP_HW_CURSOR.read_text().split('#"""\n', 1)[1].split('"""#', 1)[0]
    return command_line("$want = 1\n" + textwrap.dedent(script))


def save_display_frame(path: Path, out: Path) -> None:
    """The last published BVFB frame (XRGB8888) as a PPM."""
    data = path.read_bytes()
    magic, _, width, height, stride = struct.unpack_from("<5I", data, 0)
    if magic != 0x42564642 or not width or not height:
        return
    rgb = bytearray(width * height * 3)
    for y in range(height):
        row = data[64 + y * stride:64 + y * stride + width * 4]
        rgb[y * width * 3:(y + 1) * width * 3] = bytes(
            b for x in range(width) for b in (row[4 * x + 2], row[4 * x + 1], row[4 * x]))
    out.write_bytes(b"P6 %d %d 255\n" % (width, height) + bytes(rgb))


def animation_bar(view, seq: int) -> tuple[int, int, int] | None:
    """display_animation's white bar on black, away from the yellow counter. BVFB is XRGB8888."""
    width, height, stride, fourcc = struct.unpack_from("<4I", view, 8)
    if (fourcc != 0x34325258 or not width or not height or stride < width * 4
            or 64 + height * stride > len(view)):
        return None
    # The bar spans the window; the software cursor can cover the center row.
    start = 64 + (height // 4) * stride
    row = view[start:start + width * 4]
    if struct.unpack_from("<Q", view, 24)[0] != seq:
        return None  # the pixels changed after the publication sample
    blue = row[0::4]
    if blue != row[1::4] or blue != row[2::4]:
        return None
    # At 125% scale Windows blends up to two pixels at each edge. Track only the white core.
    bar = re.fullmatch(rb"\x00*[\x01-\xfe]{0,2}(\xff+)[\x01-\xfe]{0,2}\x00*", blue)
    if not bar:
        return None
    left, right = bar.span(1)
    # 24 logical pixels, possibly DPI-scaled (up to 500%) or clipped at the right edge.
    if right - left > 24 * 5 or (right - left < 24 and right != width):
        return None
    return width, height, left


def animation_metrics(samples) -> dict:
    """Time holds between observations, but completed changes between publication stamps."""
    skipped = unreadable = changes = longest = 0
    previous = held = None
    changed_at = held_since = longest_hold = 0
    for seq_delta, published, observed, bar in samples:
        # A matching bar includes width and height. Stop at the last good read,
        # never at a later change, a break in coverage or the end of the window.
        if bar is not None and bar == held and seq_delta in (0, 2):
            longest_hold = max(longest_hold, observed - held_since)
        else:
            held_since = observed
        held = bar

        if not seq_delta:  # baseline (None) or repeat (0): no new publication
            continue
        skipped += max(0, seq_delta // 2 - 1)
        if bar is None:
            unreadable += 1
        elif previous is None or seq_delta != 2 or bar[:2] != previous[:2]:
            changed_at = published  # first visible position in a new run, not the pre-window baseline
        elif bar != previous:
            changes += 1
            if published > changed_at > 0:  # older writers leave unknown times at zero
                longest = max(longest, published - changed_at)
            changed_at = published
        previous = bar
    out = {"display-skipped-publishes": skipped, "display-bar-unreadable": unreadable,
           "display-bar-changes": changes}
    if longest:
        out["display-bar-gap-ms-max"] = round(longest / 1e6, 1)
    if longest_hold:
        out["display-bar-hold-ms-max"] = round(longest_hold / 1e6, 1)
    return out


def consume_display(path: Path, seconds: float, hz: float = 120.0, *, animation: bool = False) -> dict:
    """Read display.fb like the app's display link: each tick take the published frame (even
    sequence at byte 24, publish time at 48) and post a frame request (CLOCK_UPTIME_RAW ns at 32).
    For display_animation only, also observe bar changes in BVFB, not onscreen presentation."""
    fd = os.open(path, os.O_RDWR)
    try:
        view = mmap.mmap(fd, 0 if animation else 64, mmap.MAP_SHARED, mmap.PROT_READ)
        if struct.unpack_from("<I", view, 0)[0] != 0x42564642:
            return {}
        frames, last_seq, ages, stamps = 0, None, [], []
        bars, requests = [], []
        start = time.perf_counter()
        tick = start
        while time.perf_counter() - start < seconds:
            seq = struct.unpack_from("<Q", view, 24)[0]
            published = struct.unpack_from("<Q", view, 48)[0]
            # A publish between the reads can pair an old sequence with the next frame's time.
            stable = seq % 2 == 0 and struct.unpack_from("<Q", view, 24)[0] == seq
            now = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)
            delta = seq - last_seq if stable and last_seq is not None else None
            if stable:
                last_seq = seq
            if delta:
                frames += 1
                stamps.append(published)
                ages.append((now - published) / 1e6)
            if animation and stable:
                # Include a frozen baseline, but never its pre-window time. A busy
                # header is not a gap if the next stable sequence is still adjacent.
                bars.append((delta, published, now, animation_bar(view, seq)))
            os.pwrite(fd, struct.pack("<Q", now), 32)
            requests.append(now)
            tick += 1 / hz
            wait_for_sample(tick - time.perf_counter())
        view.close()
    finally:
        os.close(fd)
    gaps = sorted((b - a) / 1e6 for a, b in zip(stamps, stamps[1:]))
    ages.sort()
    out = {"display-fps": round(frames / seconds, 1)}
    out.update(host_intervals("display-request", requests))
    if animation:
        out.update(animation_metrics(bars))
    if gaps:
        out.update({"display-frame-ms-p50": round(gaps[len(gaps) // 2], 1),
                    "display-frame-ms-p95": round(gaps[int(len(gaps) * 0.95)], 1),
                    "display-age-ms-p95": round(ages[int(len(ages) * 0.95)], 1)})
    return out


def resize_display(engine: Engine, record: dict, request: str) -> bool:
    """Confirm the requested mode and scale before scoring the display, then wait for Windows to repaint."""
    mode, _, scale = request.partition("@")
    seen = engine.resize(request, time.monotonic() + 120)
    record["resize"] = seen
    if not re.search(rf" after={mode} .*result=0$", seen.get("display", "")):
        record["errors"].append(f"resize {request}: mode not applied: {seen.get('display', 'no BVDISPLAY')}"[:300])
        return False
    if scale and not re.search(rf" after={scale} .*result=0$", seen.get("dpi", "")):
        record["errors"].append(f"resize {request}: scale not applied: {seen.get('dpi', 'no BVDPI')}"[:300])
        return False
    time.sleep(5)
    return True


def display_test(engine: Engine, record: dict) -> None:
    host = {}
    consumer = None
    if isinstance(engine, BridgeVM) and engine.display_fb.exists():
        consumer = threading.Timer(3.0, lambda: host.update(consume_display(engine.display_fb, 6.0, animation=True)))
        consumer.start()  # allow the guest window to start animating
    try:
        code, text = engine.run(command_line(display_animation(10000)), time.monotonic() + 120)
    finally:
        if consumer is not None:
            consumer.cancel()  # an early failure need not start a new sampling window
            consumer.join()
    if record_guest_metrics(record, "display", code, text):
        record["bench"].update(host)


def guard_pids(engine: Engine, record: dict):
    """The agent's PowerShell children other than the guard itself, or None without a successful answer."""
    try:
        code, text = engine.run(command_line(OVERLAP_GUARD), time.monotonic() + 60)
    except (TimeoutError, RuntimeError, ConnectionError, OSError):
        return None
    if code:
        record["errors"].append(f"overlap guard: exit={code}: {text.strip()[:200]}")
        return None
    match = re.search(r"^BVGUARD pids=([0-9,]*)\r?$", text, re.M)
    return None if match is None else {int(p) for p in match.group(1).split(",") if p}


class NoAnswer(Exception):
    """A harness command (the overlap guard, the DNS block, a byte count) got no answer. Its late reply may still be
    in the agent stream, where the next command would take it as its own, so the boot is invalid and sends no more
    guest commands before its shutdown."""


def guard_lost(record: dict, window: str) -> NoAnswer:
    record["errors"].append(f"overlap guard before {window}: no answer")
    record["invalid"] = f"the overlap guard gave no answer before {window}"
    return NoAnswer(window)


def overlap_check(engine: Engine, record: dict, baseline, window: str) -> None:
    """--overlap-guard: a guest process started after READY and still alive as `window` opens marks the boot invalid."""
    pids = guard_pids(engine, record)
    if pids is None:
        raise guard_lost(record, window)
    if pids - baseline:
        record["errors"].append(f"overlap guard before {window}: processes {sorted(pids - baseline)} still running")
        record.setdefault("invalid", f"a bench process was still running when {window} opened")


def harness_command(engine: Engine, record: dict, script: str, timeout_s: float, what: str) -> str:
    """The output of a harness command; no answer makes the boot invalid and raises NoAnswer."""
    try:
        code, text = engine.run(command_line(script), time.monotonic() + timeout_s)
    except (TimeoutError, RuntimeError, ConnectionError, OSError) as error:
        record["errors"].append(f"{what}: no answer: {type(error).__name__}: {error}"[:300])
        record.setdefault("invalid", f"the {what} gave no answer")
        raise NoAnswer(what) from error
    if code:
        record["errors"].append(f"{what}: exit={code}: {text.strip()[:200]}")
        record.setdefault("invalid", f"the {what} failed")
        raise NoAnswer(what)
    return text


def dns_block(engine: Engine, record: dict) -> None:
    """--guest-dns-block: no DNS for the guest (see GUEST_DNS_BLOCK). An answer that still lists another server marks
    the boot invalid. The setting stays on the disk clone, so the boots after the first start blocked."""
    text = harness_command(engine, record, GUEST_DNS_BLOCK, 120, "guest DNS block")
    record["guest_dns"] = text.strip()[-600:]
    line = next((row for row in text.splitlines() if row.startswith("BVDNS adapters=")), None)
    servers = {s for listed in re.findall(r"\d+/\d+=(\S*)", line or "") for s in listed.split(",") if s}
    if line is None or servers - {"127.0.0.1", "::1"}:
        record["errors"].append(f"guest DNS block did not apply: {record['guest_dns'][:300]}")
        record.setdefault("invalid", "the guest DNS block did not apply")


def guest_net_bytes(engine: Engine, record: dict, when: str) -> None:
    """--guest-dns-block: the guest adapters' byte counters, so traffic beyond the bench's own shows on both engines."""
    text = harness_command(engine, record, GUEST_NET_BYTES, 60, f"guest net bytes {when}")
    match = re.search(r"BVNET rx=(\d+) tx=(\d+)", text)
    if match is None:
        record["errors"].append(f"guest net bytes {when}: no answer: {text.strip()[:200]}")
    else:
        record.setdefault("guest_net_bytes", {})[when] = {"rx": int(match.group(1)), "tx": int(match.group(2))}


def nat_stats(log: bytes) -> dict | None:
    """The BridgeVM probe's last `virtio-net NAT stats:` line (printed at exit) as key/value strings."""
    lines = re.findall(rb"virtio-net NAT stats: ([^\n]*)", log)
    return dict(re.findall(r"(\w+)=(\S+)", lines[-1].decode("utf-8", "replace"))) if lines else None


def one_boot(engine: Engine, boot_dir: Path, args) -> dict:
    record = {"boot": int(boot_dir.name.split("-")[1]), "loadavg_start": os.getloadavg(), "bench": {}, "errors": []}
    # The same engine object is reused across boots. A failed launch may leave
    # the previous process attached, or a new one waiting for its agent socket.
    previous = getattr(engine, "proc", None)
    try:
        engine.start(boot_dir)
        previous = None
        record.update(engine.wait_ready(time.monotonic() + args.ready_timeout))
        try:
            if args.guest_dns_block:
                dns_block(engine, record)
                guest_net_bytes(engine, record, "ready")
            baseline = guard_pids(engine, record) if args.overlap_guard else None
            if args.overlap_guard and baseline is None:
                raise guard_lost(record, "the settle window")
            time.sleep(args.settle_s)
            if baseline is not None:
                overlap_check(engine, record, baseline, "idle")
            first = cpu_and_rss(engine.vmm_pid) if engine.vmm_pid else None
            idle_started = time.monotonic()
            diag = os.environ.get("BVBENCH_SAMPLE") and engine.vmm_pid
            if diag:  # where the idle time goes: per-thread times around the window, plus a stack sample
                threads_before = subprocess.run(["ps", "-M", "-p", str(engine.vmm_pid)], capture_output=True,
                                                text=True).stdout
                subprocess.Popen(["/usr/bin/sample", str(engine.vmm_pid), "5", "-file", str(boot_dir / "idle-sample.txt")],
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(args.idle_s)
            second = cpu_and_rss(engine.vmm_pid) if engine.vmm_pid else None
            idle_elapsed = time.monotonic() - idle_started
            if diag:
                after = subprocess.run(["ps", "-M", "-p", str(engine.vmm_pid)], capture_output=True, text=True).stdout
                (boot_dir / "idle-threads.txt").write_text(threads_before + "\n----\n" + after)
            if first and second and idle_elapsed > 0:
                record["idle_window_s"] = round(idle_elapsed, 3)
                record["idle_cpu_pct"] = round((second[0] - first[0]) / idle_elapsed * 100, 1)
                record["rss_mib"] = round(second[1] / 1024)
                if engine.vmm_pid and (footprint := footprint_mib(engine.vmm_pid)) is not None:
                    record["footprint_mib"] = footprint
            if args.pointer:
                try:
                    pointer_test(engine, record)
                except (TimeoutError, RuntimeError, ConnectionError, OSError) as error:
                    record["errors"].append(f"pointer: {type(error).__name__}: {error}")
            if args.desktop_mode:
                try:
                    code, text = engine.run(command_line(desktop_mode(args.desktop_mode == "native")), time.monotonic() + 60)
                    measured = record_guest_metrics(record, "desktop-mode", code, text)
                    if measured and isinstance(engine, BridgeVM) and engine.display_fb.exists():
                        save_display_frame(engine.display_fb, boot_dir / "desktop.pnm")
                except (TimeoutError, RuntimeError, ConnectionError, OSError) as error:
                    record["errors"].append(f"desktop-mode: {type(error).__name__}: {error}")
            # Before the display test, so the HDA tick (it runs only while a guest stream does) charges the
            # platform-lock holds of the mode switch and the animation.
            if args.audio:
                try:
                    code, text = engine.run(command_line(audio_loop(1800)), time.monotonic() + 60)
                    if code != 0 or "BVAUDIO rv=0" not in text:
                        record["errors"].append(f"audio: exit={code} {text.strip()[:200]}")
                except (TimeoutError, RuntimeError, ConnectionError, OSError) as error:
                    record["errors"].append(f"audio: {type(error).__name__}: {error}")
            if args.display:
                try:
                    if not args.resize or resize_display(engine, record, args.resize):
                        display_test(engine, record)
                except (TimeoutError, RuntimeError, ConnectionError, OSError) as error:
                    record["errors"].append(f"display: {type(error).__name__}: {error}")
            if args.shutdown_diag:  # how the previous shutdown of this disk spent its time (guest's own log)
                script = ("Get-WinEvent -LogName 'Microsoft-Windows-Diagnostics-Performance/Operational' -MaxEvents 12 "
                          "-ErrorAction SilentlyContinue | Where-Object { $_.Id -ge 200 -and $_.Id -le 206 } | "
                          "ForEach-Object { $x = [xml]$_.ToXml(); $d = ($x.Event.EventData.Data | Where-Object { $_.'#text' } | "
                          "ForEach-Object { $_.Name + '=' + $_.'#text' }) -join ' '; "
                          "'{0:o} {1} {2}' -f $_.TimeCreated, $_.Id, $d }")
                try:
                    _, text = engine.run(command_line(script), time.monotonic() + 60)
                    record["shutdown_diag"] = text.strip()[-4000:]
                except (TimeoutError, RuntimeError, ConnectionError, OSError) as error:
                    record["errors"].append(f"shutdown-diag: {type(error).__name__}: {error}")
            if args.stall_idle:
                try:
                    code, text = engine.run(command_line(stall_idle(8000)), time.monotonic() + 120)
                    record_guest_metrics(record, "stall-idle", code, text)
                except (TimeoutError, RuntimeError, ConnectionError, OSError) as error:
                    record["errors"].append(f"stall-idle: {type(error).__name__}: {error}")
            if args.stall:
                try:
                    code, text = engine.run(command_line(stall_under_flush(8000)), time.monotonic() + 120)
                    record_guest_metrics(record, "stall", code, text)
                except (TimeoutError, RuntimeError, ConnectionError, OSError) as error:
                    record["errors"].append(f"stall: {type(error).__name__}: {error}")
            suite = SUITE + ([("net-download", net_download(args.blob_url, hashlib.sha256(_Blob.payload).hexdigest()))]
                             if args.net else [])
            only = None if args.only is None else set(args.only.split(","))
            if args.guest_dns_block:
                guest_net_bytes(engine, record, "before")
            for name, script in ([] if args.skip_suite else [t for t in suite if only is None or t[0] in only]):
                if baseline is not None:
                    overlap_check(engine, record, baseline, name)
                started = time.monotonic()
                try:
                    code, text = engine.run(command_line(script), time.monotonic() + 600)
                    record_guest_metrics(record, name, code, text)
                except (TimeoutError, RuntimeError, ConnectionError) as error:
                    record["errors"].append(f"{name}: {error}")
                    break
                record.setdefault("bench_wall_s", {})[name] = round(time.monotonic() - started, 2)
            if args.guest_dns_block:
                guest_net_bytes(engine, record, "after")
            if args.hw_cursor and record["boot"] == 1:  # applies from the next Windows start: boot 2 on
                try:
                    _, text = engine.run(hw_cursor_command(), time.monotonic() + 120)
                    record["hw_cursor"] = next((line.strip() for line in text.splitlines()
                                                if line.startswith("BVCURSOR ")), "")
                    if record["hw_cursor"] not in ("BVCURSOR result=set", "BVCURSOR result=already"):
                        record["errors"].append(f"hw-cursor: {text.strip()[:300]}")
                except (TimeoutError, RuntimeError, ConnectionError, OSError) as error:
                    record["errors"].append(f"hw-cursor: {type(error).__name__}: {error}")
        except NoAnswer:
            pass  # invalid: no more guest commands, straight to the shutdown
        except QemuReplyLost as error:
            reason = str(error)
            record["errors"].append(reason)
            record.setdefault("invalid", reason)
        shutdown_boot(engine, record)
    except BaseException as error:
        reason = f"boot: {type(error).__name__}: {error}"
        record["errors"].append(reason)
        record.setdefault("invalid", reason)
        proc = getattr(engine, "proc", None)
        if proc is not None and proc is not previous:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
            record["process_status"] = proc.wait()
        if not isinstance(error, Exception):  # SIGTERM (SystemExit) or Ctrl-C ends the campaign
            raise
    record["loadavg_end"] = os.getloadavg()
    return record


def shutdown_boot(engine: Engine, record: dict) -> None:
    """The guest's own shutdown, timed, then the runner's exit."""
    stop_started = time.monotonic()
    engine.request_shutdown()
    while engine.vmm_alive() and time.monotonic() < stop_started + SHUTDOWN_TIMEOUT_S:
        if "guest_off_ms" not in record and getattr(engine, "guest_off_seen", lambda: False)():
            record["guest_off_ms"] = round((time.monotonic() - stop_started) * 1000)
        time.sleep(0.1)
    off = not engine.vmm_alive()
    if not off:
        reason = f"shutdown: the VMM still ran {SHUTDOWN_TIMEOUT_S} s after the request"
        record["errors"].append(reason)
        record.setdefault("invalid", reason)
    elapsed_ms = round((time.monotonic() - stop_started) * 1000)
    exited = engine.stop(time.monotonic() + SHUTDOWN_TIMEOUT_S)
    # QEMU itself or BridgeVM's launcher, not the guest command's exit code.
    status = engine.proc.returncode
    record["process_status"] = status
    record["clean_exit"] = off and exited and status == 0
    if record["clean_exit"]:
        record["shutdown_ms"] = elapsed_ms
    elif off or exited and status != 0:
        reason = (f"shutdown: VMM exited with status {status}" if exited
                  else "shutdown: the runner did not exit without a forced stop")
        record["errors"].append(reason)
        record.setdefault("invalid", reason)
    if isinstance(engine, BridgeVM) and engine.log.exists():  # the probe's end-of-run counts
        log = engine.log.read_bytes()
        counts = re.findall(rb"virtio-gpu cursor updates=(\d+) moves=(\d+) hides=(\d+)", log)
        if counts:
            record["virtio_gpu_cursor"] = dict(zip(("updates", "moves", "hides"), map(int, counts[-1])))
        if nat_stats(log):
            record["nat_stats"] = nat_stats(log)
        holds = re.findall(rb"platform lock holds: ([^\n]*)", log)  # printed by the HDA tick as it stops
        if holds:
            record["platform_lock_holds"] = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", holds[-1].decode())}


def other_vmms(text) -> str:
    """VMM processes already running, one line each with its command line.

    Matches exact process names: matching command lines (pgrep -f) also caught
    waiter shells whose arguments name a VMM, and those filled the record."""
    pids = text(["pgrep", "-x", "hvf_gic_boot_probe|qemu-system-aarch64|tart|prl_vm_app"]).split()
    if not pids:
        return ""
    rows = text(["ps", "-o", "pid=,command=", "-p", ",".join(pids)]).splitlines()
    return "\n".join(row.strip()[:160] for row in rows)[:1200]


def identity(args) -> dict:
    def text(cmd):
        return subprocess.run(cmd, capture_output=True, text=True).stdout.strip()

    ident = {
        "engine": args.engine, "cpus": args.cpus, "ram_mib": args.ram_mib, "net": args.net,
        "guest_date": args.guest_date, "bvm_env": args.bvm_env,
        "host": text(["/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"]), "macos": platform.mac_ver()[0],
        "source_commit": text(["git", "-C", str(ROOT), "rev-parse", "HEAD"]), "disk": Path(args.disk).name,
        "other_vmms": other_vmms(text),
    }
    if args.pointer or args.display:
        ident["sample_timer"] = "kqueue" if sys.platform == "darwin" else "sleep"
    if args.engine == "bridgevm":
        ident["probe_sha256"] = hashlib.sha256(Path(args.probe).read_bytes()).hexdigest()
    else:
        ident["qemu"] = text(["qemu-system-aarch64", "--version"]).splitlines()[0]
    return ident


def stage_probe(source: Path, bin_dir: Path) -> Path:
    """Keep a private copy so later builds cannot change the running campaign."""
    source = source.resolve(strict=True)
    bin_dir.mkdir(mode=0o700)
    for contents in source.parents:
        app = contents.parent
        if (contents.name == "Contents" and app.suffix.lower() == ".app"
                and (contents / "Info.plist").is_file()):
            # The signed probe loads the app's Frameworks relative to its own path.
            staged_app = bin_dir / app.name
            subprocess.run(["/usr/bin/ditto", str(app), str(staged_app)], check=True, capture_output=True)
            return staged_app / source.relative_to(app)

    staged_probe = bin_dir / "hvf_gic_boot_probe"
    shutil.copy2(source, staged_probe)
    subprocess.run(["codesign", "--sign", "-", "--force", "--entitlements",
                    str(ROOT / "apps/macos/HvfRunner.entitlements"), str(staged_probe)],
                   check=True, capture_output=True)
    return staged_probe


def run(args) -> None:
    out = Path(args.out).resolve()  # the BridgeVM runner starts in ROOT
    results = {"identity": identity(args), "planned_boots": args.boots, "boots": []}
    out.mkdir(parents=True)
    disk, vars_fd = out / "disk.raw", out / "vars.fd"
    if args.engine == "bridgevm":
        args.probe = str(stage_probe(Path(args.probe), out / "bin"))
        results["identity"]["probe_sha256"] = hashlib.sha256(Path(args.probe).read_bytes()).hexdigest()
    engine = (Qemu if args.engine == "qemu" else BridgeVM)(args, disk, vars_fd)
    args.blob_url = blob_server() if args.net else None
    try:
        clone(Path(args.disk), disk)
        if args.engine == "qemu":  # QEMU's own empty variable store, as a fresh QEMU VM gets
            shutil.copyfile(QEMU_VARS_TEMPLATE, vars_fd)
        else:
            clone(Path(args.vars), vars_fd)
        for boot in range(1, args.boots + 1):
            boot_dir = out / f"boot-{boot}"
            boot_dir.mkdir()
            results["boots"].append(one_boot(engine, boot_dir, args))
            # Keep the last complete checkpoint readable if a write is interrupted.
            pending = out / "results.json.tmp"
            try:
                pending.write_text(json.dumps(results, indent=2) + "\n")
                pending.replace(out / "results.json")
            finally:
                pending.unlink(missing_ok=True)
            print(json.dumps(results["boots"][-1]), flush=True)
    finally:
        if not args.keep_media:
            disk.unlink(missing_ok=True)
            vars_fd.unlink(missing_ok=True)


def summary(path: str) -> dict:
    data = json.loads(Path(path).read_text())
    # New receipts retain the campaign's intent even if it stops after the warm-up.
    single_boot_run = data.get("planned_boots", len(data["boots"])) == 1
    measured = [b for b in data["boots"] if single_boot_run or b["boot"] > 1]
    for boot in measured:
        # Older receipts could record an aborted boot or unclean shutdown without setting invalid.
        if "invalid" not in boot:
            aborted = next((e for e in boot["errors"] if e.startswith("boot: ")), None)
            if aborted:
                boot["invalid"] = aborted
            elif boot.get("clean_exit") is False:
                boot["invalid"] = next((e for e in boot["errors"] if e.startswith("shutdown:")),
                                       "shutdown: clean exit not confirmed")
            elif data["identity"]["engine"] == "qemu":
                # The old socket reader could take a late reply as the next command's result.
                lost = next((e for e in boot["errors"] if re.search(
                    r": (?:TimeoutError: )?no reply for: |: (?:ConnectionError: )?agent socket closed$", e)), None)
                if lost:
                    boot["invalid"] = f"QEMU agent reply was lost: {lost}"
    boots = [b for b in measured if "invalid" not in b]
    for boot in boots:  # results written before multi-metric scripts were recorded
        for error in boot["errors"]:
            legacy = re.match(r"^[\w-]+: exit=0 no value: (.*)", error, re.S)
            if legacy:
                boot["bench"].update({k: v for k, (v, _) in parse_bvbench(legacy[1]).items()})
        # Older receipts could include RTT scores from before a failed echo in the same probe.
        if any(error.startswith("agent rtt: exit=") for error in boot["errors"]):
            for metric in ("agent-cmd-hz", "agent-rtt-p50", "agent-rtt-p95"):
                boot["bench"].pop(metric, None)
        # Before resize was required, the display workload could run at the wrong mode or scale.
        if any(error.startswith("resize ") for error in boot["errors"]):
            boot["bench"].pop("guest-render-fps", None)
            for metric in list(boot["bench"]):
                if metric.startswith("display-"):
                    del boot["bench"][metric]
        # Existing receipts may have collected a rate without validating the payload.
        if not verified_download(boot["bench"]):
            boot["bench"].pop("net-download", None)
    keys = ["ready_wall_ms", "boot_timer_desktop_ms", "idle_cpu_pct", "rss_mib", "footprint_mib", "guest_off_ms", "shutdown_ms"]
    table = {k: [b[k] for b in boots if k in b] for k in keys}
    for name in sorted({n for b in boots for n in b["bench"]}):
        table[name] = [b["bench"][name] for b in boots if name in b["bench"]]
    return {"identity": data["identity"], "median": {k: statistics.median(v) for k, v in table.items() if v},
            "samples": {k: v for k, v in table.items() if v},
            "invalid": [f"boot {b['boot']}: {b['invalid']}" for b in measured if "invalid" in b]}


def compare(a: str, b: str) -> None:
    left, right = summary(a), summary(b)
    names = (left["identity"]["engine"], right["identity"]["engine"])
    mixed_timers = left["identity"].get("sample_timer", "sleep") != right["identity"].get("sample_timer", "sleep")
    if mixed_timers:
        print("Host sample timers differ. Cursor and display results are shown without a ranking.")
    for name, side in zip(names, (left, right)):
        for reason in side["invalid"]:
            print(f"{name}: left out, {reason}")
        if not side["median"]:
            print(f"{name}: no valid measured boot")
    print(f"{'metric':28} {names[0]:>12} {names[1]:>12}  better")
    lower_better = {"ready_wall_ms", "boot_timer_desktop_ms", "idle_cpu_pct", "rss_mib", "footprint_mib", "guest_off_ms", "shutdown_ms",
                    "cursor-interval-p50", "cursor-interval-p95", "agent-rtt-p50", "agent-rtt-p95",
                    "stall-max", "stall-p99", "stall-over-20ms", "stall-idle-max", "stall-idle-p99",
                    "stall-idle-over-5ms", "display-frame-ms-p50", "display-frame-ms-p95",
                    "display-age-ms-p95", "pointer-display-frame-ms-p50", "pointer-display-frame-ms-p95",
                    "pointer-display-age-ms-p95", "pointer-cursor-gap-ms-p50", "pointer-cursor-gap-ms-p95",
                    "pointer-cursor-lag-ms-p50", "pointer-cursor-lag-ms-p95"}
    for key in left["median"].keys() | right["median"].keys():
        x, y = left["median"].get(key), right["median"].get(key)
        if x is None or y is None:
            print(f"{key:28} {x!s:>12} {y!s:>12}")
            continue
        if (mixed_timers and key.startswith(("cursor-", "pointer-", "display-", "guest-render-"))) or (
                key not in HIGHER_IS_BETTER and key not in lower_better):
            # Resolution, transfer size and other context describe the run, not a winner.
            print(f"{key:28} {x:>12.1f} {y:>12.1f}")
            continue
        higher = key not in lower_better
        win = names[0] if (x > y) == higher and x != y else names[1] if x != y else "tie"
        ratio = (x / y if higher else y / x) if x and y else float("nan")
        print(f"{key:28} {x:>12.1f} {y:>12.1f}  {win} ({ratio:.2f}x {names[0]}/{names[1]})")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="mode", required=True)
    r = sub.add_parser("run")
    r.add_argument("--engine", choices=["bridgevm", "qemu"], required=True)
    r.add_argument("--disk", required=True)
    r.add_argument("--vars", required=True)
    r.add_argument("--out", required=True)
    r.add_argument("--probe", default=str(ROOT / "target/release/examples/hvf_gic_boot_probe"),
                   help="BridgeVM probe executable from a packaged app or standalone build")
    r.add_argument("--boots", type=int, default=2)
    r.add_argument("--cpus", type=int, default=4)
    r.add_argument("--ram-mib", type=int, default=6144)
    r.add_argument("--net", action="store_true")
    r.add_argument("--pointer", action="store_true", help="cursor update rate per input route")
    r.add_argument("--hw-cursor", action="store_true",
                   help="BridgeVM virtio-gpu: switch viogpudo's hardware cursor on at the end of boot 1 (as the app does)")
    r.add_argument("--desktop-mode", choices=["report", "native"],
                   help="Windows desktop resolution (native: first switch to the display's largest mode)")
    r.add_argument("--skip-suite", action="store_true", help="only boot, idle, optional pointer/net, shutdown")
    r.add_argument("--overlap-guard", action="store_true",
                   help="mark a boot invalid if a guest process started after READY is still running when the idle"
                        " window or a suite test opens")
    r.add_argument("--guest-dns-block", action="store_true",
                   help="right after READY point the guest's DNS at its own loopback so Windows cannot reach its update"
                        " servers (the benches use IP addresses); record the guest's adapter bytes around the suite")
    r.add_argument("--only", help="comma-separated suite tests to run (e.g. mem-first-touch,net-download)")
    r.add_argument("--no-xhci", action="store_true", help="BridgeVM without the USB controller (diagnostics)")
    r.add_argument("--qemu-arg", action="append", default=[], help="extra QEMU argument; {boot} expands to the boot dir")
    r.add_argument("--display", action="store_true", help="guest animation; BridgeVM also counts frames reaching the host")
    r.add_argument("--resize", metavar="WxH[@P]",
                   help="BridgeVM with --display: before the animation ask for this guest mode (and Windows scale P%%)"
                        " as the app does, and wait until the agent applied it")
    r.add_argument("--stall", action="store_true", help="guest timer gaps while another thread flushes files")
    r.add_argument("--stall-idle", action="store_true", help="the same timer gaps with no other load")
    r.add_argument("--shutdown-diag", action="store_true", help="record the guest's own shutdown timing events")
    r.add_argument("--audio", action="store_true",
                   help="loop silent guest audio during the tests (BridgeVM: HDA on, which prints the platform lock holds)")
    r.add_argument("--settle-s", type=float, default=60)
    r.add_argument("--idle-s", type=float, default=30)
    r.add_argument("--ready-timeout", type=float, default=600)
    r.add_argument("--keep-media", action="store_true")
    r.add_argument("--bvm-env", action="append", default=[], metavar="KEY=VALUE",
                   help="extra BridgeVM probe environment (use --probe and --guest-date for campaign identity)")
    # The canonical images' account passwords expire after their preparation date.
    r.add_argument("--guest-date", default="2026-08-01T00:00:00", help="guest RTC start, UTC")
    c = sub.add_parser("compare")
    c.add_argument("a")
    c.add_argument("b")
    args = parser.parse_args()
    if args.mode == "run":
        if args.boots < 1:
            parser.error("--boots must be at least 1")
        if args.only is not None:
            selected = set(args.only.split(",")) - {""}
            known = [n for n, _ in SUITE] + ["net-download"]
            if args.skip_suite:
                parser.error("--only cannot be used with --skip-suite")
            if not selected:
                parser.error("--only must name a workload")
            if unknown := selected - set(known):
                parser.error(f"--only: unknown tests {sorted(unknown)}; known: {known}")
            if "net-download" in selected and not args.net:
                parser.error("--only: net-download requires --net")
    if getattr(args, "resize", None):
        if not re.fullmatch(r"[1-9]\d*x[1-9]\d*(@[1-9]\d*)?", args.resize):
            parser.error(f"--resize: expected WxH or WxH@P, got {args.resize!r}")
        if args.engine != "bridgevm" or not args.display or args.no_xhci:
            parser.error("--resize needs --engine bridgevm, --display and the live input file (no --no-xhci)")
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))  # kill the VM and drop media clones
    run(args) if args.mode == "run" else compare(args.a, args.b)


if __name__ == "__main__":
    main()
