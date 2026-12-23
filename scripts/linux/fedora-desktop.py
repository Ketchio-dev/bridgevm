"""One test pattern: draw it inside GNOME, check the probe's live scanout on macOS."""

import subprocess
import sys
import time
from pathlib import Path


BARS = ((230, 42, 89), (29, 204, 171), (252, 188, 35), (64, 88, 222))


def window():
    import gi

    gi.require_version("Gtk", "4.0")
    from gi.repository import GLib, Gtk

    loop = GLib.MainLoop()
    painted = False

    def draw(_area, cr, width, height):
        nonlocal painted
        for index, rgb in enumerate(BARS):
            cr.set_source_rgb(*(value / 255 for value in rgb))
            cr.rectangle(index * width / 4, 0, width / 4, height)
            cr.fill()
        # Leave the window up across multiple live exports, starting at paint.
        if not painted:
            painted = True
            GLib.timeout_add_seconds(10, loop.quit)

    def dismiss_overview():
        # Shell signals service readiness before the startup overview appears.
        subprocess.run([
            "busctl", "--user", "set-property", "org.gnome.Shell", "/org/gnome/Shell",
            "org.gnome.Shell", "OverviewActive", "b", "false",
        ], check=True)
        return True

    GLib.timeout_add_seconds(2, dismiss_overview)
    view = Gtk.DrawingArea()
    view.set_draw_func(draw)
    win = Gtk.Window(title="BridgeVM — Fedora Wayland scanout", child=view)
    win.maximize()
    win.present()
    loop.run()


def sample(frame):
    # LiveDisplayExporter writes P6 with an atomic rename. Sample well inside
    # each bar on two rows, away from the GNOME panel and window decorations.
    header = frame.split(b"\n", 3)
    if len(header) != 4 or header[0] != b"P6" or header[2] != b"255":
        return False, "invalid PPM header"
    width, height = map(int, header[1].split())
    pixels = header[3]
    if width < 320 or height < 240 or len(pixels) != width * height * 3:
        return False, f"invalid PPM geometry {width}x{height}"
    samples = []
    for y in (height // 3, 2 * height // 3):
        for x in (1, 3, 5, 7):
            offset = 3 * (y * width + x * width // 8)
            samples.append(tuple(pixels[offset : offset + 3]))
    matched = all(
        abs(a - b) <= 12
        for actual, expected in zip(samples, BARS * 2)
        for a, b in zip(actual, expected)
    )
    return matched, f"{width}x{height} RGB samples: {samples}"


def watch(path, log, command):
    # Serial is written only at exit. Catch the GTK window before the scene
    # or shutdown replaces it. Never append diagnostics to the probe report.
    matched, detail = False, "no virtio-gpu frame exported"
    last = None
    with subprocess.Popen(command) as probe:
        while not matched:
            exited = probe.poll() is not None
            if path.exists():
                timestamp = path.stat().st_mtime_ns
                if timestamp != last:
                    last = timestamp
                    matched, detail = sample(path.read_bytes())
            if exited:
                break
            time.sleep(0.25)
        result = "matched" if matched else "NOT matched"
        log.write_text(f"Fedora GTK Wayland pattern {result}: {detail}\n")
        return probe.wait() or int(not matched)


if __name__ == "__main__":
    if sys.argv[1:] == ["--window"]:
        window()
    else:
        sys.exit(watch(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3:]))
