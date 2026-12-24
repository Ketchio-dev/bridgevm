"""xHCI input, host-driven resize and HDA playback: assert in Fedora, drive from macOS."""

import glob
import os
import re
import select
import struct
import subprocess
import sys
import time
from pathlib import Path


READY = "Fedora devices ready for input"  # fedora-smoke.sh passes this marker to the probe.
SIZE = "1440x900"
# The probe types the key itself when it sees READY on the UART. Serial reaches
# the host only at exit, so its live report of that key is our cue for the rest.
CUE = b"xHCI setup-input injection setup-input fired:"
COMMANDS = f"POINTER click:16384x16384\nRESIZE {SIZE}\n"
KEY_A, KEY_RIGHT, BTN_LEFT = 30, 106, 272
APP_COMMANDS = ("KEY right\n", "POINTER click:20480x16384\n", f"RESIZE {SIZE}\n")
# One second of 48 kHz S16 stereo. Every frame is unique, so a lost, repeated,
# scaled or swapped sample cannot match.
PCM = b"".join(struct.pack("<HH", i, 65535 - i) for i in range(1, 48001))


def report(line):
    # Reopen for each message: getty can hang up an earlier descriptor.
    with open("/dev/ttyAMA0", "w") as tty:
        tty.write(f"\n{line}\n")


def wait_taps(fds, seconds=30, key=KEY_A):
    seen = {key: [], BTN_LEFT: []}
    sources = {}
    end = time.monotonic() + seconds
    while any(values != [1, 0] for values in seen.values()):
        left = end - time.monotonic()
        if left <= 0:
            name = "KEY_RIGHT" if key == KEY_RIGHT else "KEY_A"
            raise RuntimeError(f"want press, release for {name} and BTN_LEFT; got {seen}")
        for fd in select.select(fds, [], [], left)[0]:
            _, _, kind, code, value = struct.unpack("llHHi", os.read(fd, 24))
            if kind == 1 and code in seen and value != 2:  # 2 is autorepeat
                # Keyboard and pointer may be separate, but each tap belongs to one node.
                if sources.setdefault(code, fd) != fd:
                    raise RuntimeError(f"input code {code} came from different devices")
                seen[code].append(value)


def active_modes(state):
    return re.findall(r'^\s*mode: "(\d+x\d+)"', state, re.M)


def guest_modes():
    return [mode for path in glob.glob("/sys/kernel/debug/dri/*/state")
            for mode in active_modes(Path(path).read_text())]


def play():
    codec = Path("/proc/asound/card0/codec#0").read_text().splitlines()[0]
    # The device applies the DAC volume to the samples. Only 0 dB is exact.
    controls = subprocess.run(["amixer", "-c", "0", "scontrols"], check=True,
                              capture_output=True, text=True).stdout
    for name in re.findall(r"'([^']+)'", controls):
        subprocess.run(["amixer", "-q", "-c", "0", "sset", name, "100%", "unmute"], capture_output=True)
    run = subprocess.run(["timeout", "20", "aplay", "-q", "-D", "hw:0,0", "-t", "raw", "-f", "S16_LE",
                          "-r", "48000", "-c", "2"], input=PCM, capture_output=True)
    notes = " ".join(run.stderr.decode(errors="replace").split())
    if run.returncode:
        raise RuntimeError(f"aplay exit {run.returncode}: {notes}")
    return f"{codec} {notes}".strip()


def guest(app_input=False):
    try:
        # Only USB nodes: the ACPI power button is an input device too.
        nodes = [f"/dev/input/{Path(path).name}" for path in glob.glob("/sys/class/input/event*")
                 if "/usb" in os.path.realpath(path)]
        fds = [os.open(node, os.O_RDONLY) for node in nodes]
        before = guest_modes()
        if not fds or not before or SIZE in before:
            raise RuntimeError(f"cannot start: USB input {nodes}, active modes {before}")
        if app_input:
            print("evdev open", flush=True)  # Ready for the foreground user unit, not the UART trigger.
            wait_taps(fds, seconds=60, key=KEY_RIGHT)
        else:
            report(READY)
            wait_taps(fds)
        report("Fedora devices: xHCI key and button press/release OK")
        end = time.monotonic() + 30
        while SIZE not in guest_modes():
            if time.monotonic() > end:
                raise RuntimeError(f"no resize to {SIZE}; active modes {guest_modes()}")
            time.sleep(0.25)
        report(f"Fedora devices: active mode {before[0]} -> {SIZE} OK")
        report(f"Fedora devices: ALSA playback OK ({play()})")
    except Exception as error:
        report(f"Fedora devices FAILED: {error!r}")
        return 1
    report("Fedora devices guest OK")
    return 0


def pcm_result(captured):
    if PCM in captured:
        return True, f"all {len(PCM) // 4} frames exact"
    start = captured.find(PCM[:16])
    if start < 0:
        return False, f"pattern absent from {len(captured)} captured bytes ({len(captured.strip(bytes(1)))} not silent)"
    got = captured[start:]
    same = next(i for i in range(0, len(PCM), 4) if got[i:i + 4] != PCM[i:i + 4]) // 4
    return False, f"differs after {same} of {len(PCM) // 4} frames"


def drive(media, log, probe_log, command):
    cued = resized = False
    size = "none"
    frame = media / "desktop.ppm"
    app_input = command[0] == "--app-input"
    if app_input:
        # Reuse the exact GTK pattern and edge samples, without importing GTK on the host.
        import runpy
        desktop = runpy.run_path(str(Path(__file__).with_name("fedora-desktop.py")))
        step = 0
        geometry = None
        last = None
        command = command[1:]
    with subprocess.Popen(command) as probe:
        while True:
            exited = probe.poll() is not None
            if app_input and not resized and frame.exists():
                # LiveDisplayExporter replaces only changed frames. A stationary panel
                # must never trigger another input or require another identical export.
                timestamp = frame.stat().st_mtime_ns
                image = desktop["ppm"](frame.read_bytes()) if timestamp != last else None
                last = timestamp
                if image:
                    size = f"{image[0]}x{image[1]}"
                    if cued:
                        resized = size == SIZE
                    elif (not exited and size != SIZE and geometry in (None, size)
                          and desktop["panel_matches"](image, step)):
                        geometry = size
                        with (media / "input").open("a") as control:
                            control.write(APP_COMMANDS[step])
                        step += 1
                        cued = step == len(APP_COMMANDS)
            elif not app_input and not cued and CUE in probe_log.read_bytes():
                cued = True
                with (media / "input").open("a") as control:
                    control.write(COMMANDS)
            if not app_input and cued and not resized and frame.exists():
                # Atomic P6 replacement; the geometry is what the guest scans out.
                with frame.open("rb") as ppm:
                    ppm.readline()
                    size = ppm.readline().decode().strip().replace(" ", "x")
                resized = size == SIZE
            if exited:
                break
            time.sleep(0.25)
        pcm = media / "playback.pcm"
        played, detail = pcm_result(pcm.read_bytes() if pcm.exists() else b"")
        lines = [f"Fedora devices host: key cue {'seen' if cued else 'NOT seen'}",
                 f"Fedora devices host: scanout {size}, want {SIZE}",
                 f"Fedora devices host: HDA capture {detail}"]
        if app_input:
            lines[0] = f"Fedora devices host: GTK input {step}/3 (armed, Right, click)"
        if cued and resized and played:
            lines.append("Fedora devices host OK")
        # Our stdout and stderr are the probe report: keep them empty.
        # fedora-smoke.sh checks this log, so a failure still shows its details.
        log.write_text("\n".join(lines) + "\n")
        return probe.wait()


if __name__ == "__main__":
    if sys.argv[1:] in (["--guest"], ["--guest", "--app-input"]):
        sys.exit(guest("--app-input" in sys.argv))
    sys.exit(drive(*map(Path, sys.argv[1:4]), sys.argv[4:]))
