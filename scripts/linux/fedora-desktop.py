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


def ppm(frame):
    # LiveDisplayExporter writes P6 with an atomic rename.
    header = frame.split(b"\n", 3)
    if len(header) != 4 or header[0] != b"P6" or header[2] != b"255":
        return None
    width, height = map(int, header[1].split())
    pixels = header[3]
    if width < 320 or height < 240 or len(pixels) != width * height * 3:
        return None
    return width, height, pixels


def sample(width, height, pixels):
    # A left-aligned 1280-wide image still hits all four centers at 1440.
    # Check near each bar's right edge too, staying clear of the transition.
    samples = []
    for y in (height // 3, 2 * height // 3):
        for inset in (width // 8, width // 72):
            for quarter in range(1, 5):
                x = quarter * width // 4 - inset
                offset = 3 * (y * width + x)
                samples.append(tuple(pixels[offset : offset + 3]))
    matched = all(
        abs(a - b) <= 12
        for actual, expected in zip(samples, BARS * 4)
        for a, b in zip(actual, expected)
    )
    return matched, f"{width}x{height} RGB samples: {samples}"


def cube_pose(width, height, pixels):
    # Fedora 45 vkcube: require the gray field and shaded faces around the
    # teal logo. Track just the logo on a centered 16x16 grid, not unrelated
    # movement on the desktop or changes to the window decorations.
    background = faces = 0
    logo = set()
    for j in range(-15, 16, 2):
        y = height // 2 + j * height // 44
        for i in range(-15, 16, 2):
            x = width // 2 + i * height // 44
            if not 0 <= x < width:
                return None
            offset = 3 * (y * width + x)
            r, g, b = pixels[offset:offset + 3]
            if 47 <= min(r, g, b) and max(r, g, b) <= 55:
                background += 1
            elif max(r, g, b) - min(r, g, b) < 5 and 57 < r < 125:
                faces += 1
            elif r < 55 and 25 < g < 110 and 0 < b - g < 29 and g - r >= 20:
                logo.add((i, j))
    if background >= 32 and faces >= 32 and len(logo) >= 12:
        return frozenset(logo)
    return None


def watch(path, log, command):
    # Serial is written only at exit. Catch the GTK window before the scene
    # or shutdown replaces it. Never append diagnostics to the probe report.
    matched, detail = False, "no virtio-gpu frame exported"
    scene = command[0] == "--scene"
    poses = set()
    motion = 0
    # More than a cursor or a few antialiased edges changing color.
    required_motion = 24 if scene else 0
    last = None
    with subprocess.Popen(command[1:] if scene else command) as probe:
        while not matched or motion < required_motion:
            exited = probe.poll() is not None
            if path.exists():
                timestamp = path.stat().st_mtime_ns
                if timestamp != last:
                    last = timestamp
                    frame = ppm(path.read_bytes())
                    if frame and not matched:
                        matched, detail = sample(*frame)
                    elif frame and (pose := cube_pose(*frame)) is not None:
                        # Two views can differ more from each other than from
                        # the first. Count changes in one pair, not across frames.
                        if pose not in poses:
                            for previous in poses:
                                motion = max(motion, len(previous ^ pose))
                            poses.add(pose)
            if exited:
                break
            time.sleep(0.1 if scene else 0.25)
        result = "matched" if matched else "NOT matched"
        report = f"Fedora GTK Wayland pattern {result}: {detail}\n"
        if scene:
            report += f"Vulkan cube: {motion}/256 logo samples changed between poses (need {required_motion})\n"
        log.write_text(report)
        return probe.wait() or int(not matched or motion < required_motion)


if __name__ == "__main__":
    if sys.argv[1:] == ["--window"]:
        window()
    else:
        sys.exit(watch(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3:]))
